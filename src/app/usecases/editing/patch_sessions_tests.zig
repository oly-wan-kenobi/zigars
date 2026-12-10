//! Pins the patch-session safety contract. Against ordered fake ports: preview
//! never writes, apply is refused for stale preimages and policy-blocked
//! paths, an apply archives its preimages and appends its history record
//! before the first source write, revert reads only the server-side history,
//! and create/replacement/revert stay leak-free under injected allocation
//! failures. Against an in-memory workspace: whole apply/revert scenarios,
//! including forged history records, tampered archives, reused session ids,
//! sessions with unchanged files, and applies interrupted by a failing write.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const fakes = @import("../../../testing/fakes/root.zig");
const patch_sessions = @import("patch_sessions.zig");
const session_domain = @import("../../../domain/editing/patch_session.zig");
const validation = @import("../validation/workflows.zig");

/// Carries editing ports data across use case and port boundaries.
const EditingPorts = struct {
    workspace: *fakes.FakeWorkspaceStore,
    clock: *fakes.FakeClockAndIds,

    /// Returns a typed context backed by this fixture or runtime state.
    fn context(self: EditingPorts) app_context.EditingContext {
        return .{
            .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
            .workspace_store = self.workspace.port(),
            .clock_and_ids = self.clock.port(),
        };
    }
};

/// Carries validation ports data across use case and port boundaries.
const ValidationPorts = struct {
    command: *fakes.FakeCommandRunner,
    workspace: *fakes.FakeWorkspaceStore,
    clock: *fakes.FakeClockAndIds,

    /// Returns a typed context backed by this fixture or runtime state.
    fn context(self: ValidationPorts) app_context.ValidationContext {
        // Derive context values from one source so audit and response metadata do not diverge.
        return .{
            .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
            .tool_paths = .{ .zig = "zig" },
            .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
            .command_runner = self.command.port(),
            .workspace_store = self.workspace.port(),
            .clock_and_ids = self.clock.port(),
        };
    }
};

/// Provenance of the canonical-path resolution done by create and apply.
const resolve_provenance = "patch_session_resolve";
/// Provenance of the canonical-path check revert runs on recorded files.
const revert_resolve_provenance = "patch_session_revert_resolve";

/// Queues the resolution of `path`, already canonical, to `/repo/<path>`.
fn expectCanonical(workspace: *fakes.FakeWorkspaceStore, path: []const u8, provenance: []const u8) !void {
    const absolute = try std.mem.concat(std.testing.allocator, u8, &.{ "/repo/", path });
    defer std.testing.allocator.free(absolute);
    try workspace.expectResolve(.{ .path = path, .for_output = true, .provenance = provenance }, absolute);
}

/// Queues one snapshot read of `path` returning `bytes`, or FileNotFound when null.
fn expectSnapshot(workspace: *fakes.FakeWorkspaceStore, path: []const u8, bytes: ?[]const u8) !void {
    const request: ports.WorkspaceReadRequest = .{ .path = path, .max_bytes = patch_sessions.max_session_file_bytes, .provenance = "patch_session_snapshot" };
    if (bytes) |content| return workspace.expectRead(request, content);
    try workspace.expectReadError(request, error.FileNotFound);
}

/// Queues the read of the server-side history file; null means it does not exist.
fn expectHistory(workspace: *fakes.FakeWorkspaceStore, bytes: ?[]const u8) !void {
    const request: ports.WorkspaceReadRequest = .{ .path = patch_sessions.history_path_default, .max_bytes = patch_sessions.history_max_bytes, .provenance = "patch_session_history_read" };
    if (bytes) |content| return workspace.expectRead(request, content);
    try workspace.expectReadError(request, error.FileNotFound);
}

/// Queues the read of an archived preimage during revert planning.
fn expectArchiveRead(workspace: *fakes.FakeWorkspaceStore, path: []const u8, bytes: []const u8) !void {
    try workspace.expectRead(.{ .path = path, .max_bytes = patch_sessions.max_session_file_bytes, .provenance = "patch_session_revert_preimage" }, bytes);
}

/// JSON of a file identity as history records spell it; null content is a missing file.
fn identityJson(allocator: std.mem.Allocator, content: ?[]const u8) ![]u8 {
    const bytes = content orelse return allocator.dupe(u8, "{\"exists\":false,\"bytes\":0,\"sha256\":null}");
    const hash = try session_domain.sha256Hex(allocator, bytes);
    defer allocator.free(hash);
    return std.fmt.allocPrint(allocator, "{{\"exists\":true,\"bytes\":{d},\"sha256\":\"{s}\"}}", .{ bytes.len, hash });
}

/// JSON of one history file entry.
fn fileEntryJson(allocator: std.mem.Allocator, file: []const u8, before: ?[]const u8, after: []const u8, archive: ?[]const u8) ![]u8 {
    const preimage = try identityJson(allocator, before);
    defer allocator.free(preimage);
    const updated = try identityJson(allocator, after);
    defer allocator.free(updated);
    if (archive) |path| {
        return std.fmt.allocPrint(allocator, "{{\"file\":\"{s}\",\"preimage_identity\":{s},\"updated_identity\":{s},\"preimage_content_path\":\"{s}\"}}", .{ file, preimage, updated, path });
    }
    return std.fmt.allocPrint(allocator, "{{\"file\":\"{s}\",\"preimage_identity\":{s},\"updated_identity\":{s},\"preimage_content_path\":null}}", .{ file, preimage, updated });
}

/// One history record line, byte for byte as an apply writes it (no newline).
fn recordJson(allocator: std.mem.Allocator, session_id: []const u8, apply_seq: u64, goal: ?[]const u8, unix_ms: i64, entries: []const []const u8) ![]u8 {
    const files = try std.mem.join(allocator, ",", entries);
    defer allocator.free(files);
    const goal_json = if (goal) |text| try std.fmt.allocPrint(allocator, "\"{s}\"", .{text}) else try allocator.dupe(u8, "null");
    defer allocator.free(goal_json);
    return std.fmt.allocPrint(allocator, "{{\"kind\":\"zigars_patch_session_record\",\"schema_version\":1,\"session_id\":\"{s}\",\"apply_seq\":{d},\"goal\":{s},\"recorded_unix_ms\":{d},\"files\":[{s}]}}", .{ session_id, apply_seq, goal_json, unix_ms, files });
}

/// One revert marker line closing apply `apply_seq` (no newline).
fn revertMarkerJson(allocator: std.mem.Allocator, session_id: []const u8, apply_seq: u64, reason: []const u8, unix_ms: i64) ![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"kind\":\"zigars_patch_session_revert_record\",\"schema_version\":1,\"session_id\":\"{s}\",\"closed_apply_seqs\":[{d}],\"reason\":\"{s}\",\"recorded_unix_ms\":{d}}}", .{ session_id, apply_seq, reason, unix_ms });
}

test "patch session preview is apply gated and performs no writes" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try expectCanonical(&workspace, "src/main.zig", resolve_provenance);
    try expectSnapshot(&workspace, "src/main.zig", "const value = 1;\n");

    var result = try patch_sessions.replacementSession(std.testing.allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
        .operation = .preview,
        .session_id = "session-preview",
        .replacements = &.{.{ .file = "src/main.zig", .content = "const value = 2;\n" }},
        .apply = false,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.applied);
    try std.testing.expect(result.requires_apply);
    try std.testing.expect(result.safe_to_apply);
    try std.testing.expectEqual(@as(usize, 1), result.changed_file_count);
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expect(std.mem.indexOf(u8, result.files[0].diff, "-const value = 1;") != null);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "patch session apply rejects stale expected preimages before writes" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    var old_identity = try session_domain.identityFromBytes(std.testing.allocator, true, "const value = 1;\n");
    defer old_identity.deinit(std.testing.allocator);
    const expected = [_]patch_sessions.ExpectedPreimage{.{ .file = "src/main.zig", .identity = old_identity }};

    try expectCanonical(&workspace, "src/main.zig", resolve_provenance);
    try expectSnapshot(&workspace, "src/main.zig", "const value = 99;\n");

    var result = try patch_sessions.replacementSession(std.testing.allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
        .operation = .apply,
        .session_id = "session-stale",
        .replacements = &.{.{ .file = "src/main.zig", .content = "const value = 2;\n" }},
        .expected_preimages = &expected,
        .apply = true,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.applied);
    try std.testing.expect(!result.safe_to_apply);
    try std.testing.expect(result.blocked);
    try std.testing.expect(!result.files[0].expected_preimage_matched);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "patch session blocks generated and vendor paths by policy" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try expectCanonical(&workspace, "docs/tool-index.generated.md", resolve_provenance);
    try expectSnapshot(&workspace, "docs/tool-index.generated.md", null);
    try expectCanonical(&workspace, "third_party/lib.zig", resolve_provenance);
    try expectSnapshot(&workspace, "third_party/lib.zig", "const upstream = true;\n");

    var result = try patch_sessions.create(std.testing.allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
        .session_id = "session-policy",
        .paths = &.{ "docs/tool-index.generated.md", "third_party/lib.zig" },
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.safe_to_edit);
    try std.testing.expectEqualStrings("generated", result.files[0].ok.policy.classification);
    try std.testing.expectEqualStrings("vendor", result.files[1].ok.policy.classification);
    try workspace.verify();
    try clock.verify();
}

test "patch session apply records history before the source write and revert restores from it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = (EditingPorts{ .workspace = &workspace, .clock = &clock }).context();

    const before = "pub fn main() void {}\n";
    const after = "pub fn main() void {\n    _ = 1;\n}\n";
    const archive = ".zigars-cache/patch-sessions/session-apply/apply-1/0-src_main.zig.preimage";
    const before_identity = try session_domain.identityFromBytes(arena, true, before);
    const expected = [_]patch_sessions.ExpectedPreimage{.{ .file = "src/main.zig", .identity = before_identity }};
    const record = try recordJson(arena, "session-apply", 1, "test rollback", 1_700_000_000_010, &.{try fileEntryJson(arena, "src/main.zig", before, after, archive)});
    const history_after_apply = try std.mem.concat(arena, u8, &.{ record, "\n" });

    try expectCanonical(&workspace, "src/main.zig", resolve_provenance);
    try expectSnapshot(&workspace, "src/main.zig", before);
    try expectSnapshot(&workspace, "src/main.zig", before);
    try expectHistory(&workspace, null);
    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_010, .monotonic_ms = 1 });
    // The queue order is the contract: preimage archive, then history, then source.
    try workspace.expectWrite(.{ .path = archive, .bytes = before, .provenance = "patch_session_preimage" }, .{ .bytes_written = before.len });
    try workspace.expectWrite(.{ .path = patch_sessions.history_path_default, .bytes = history_after_apply, .provenance = "patch_session_history_append" }, .{ .bytes_written = history_after_apply.len });
    try workspace.expectWrite(.{ .path = "src/main.zig", .bytes = after, .provenance = "patch_session_apply", .intent = .source_mutation }, .{ .bytes_written = after.len });

    var apply_result = try patch_sessions.replacementSession(std.testing.allocator, context, .{
        .operation = .apply,
        .session_id = "session-apply",
        .goal = "test rollback",
        .replacements = &.{.{ .file = "src/main.zig", .content = after }},
        .expected_preimages = &expected,
        .apply = true,
    });
    defer apply_result.deinit(std.testing.allocator);
    try std.testing.expect(apply_result.applied);
    try std.testing.expectEqual(@as(usize, 3), workspace.writeCalls().len);

    // Revert finds the record in the server-side history only.
    const marker = try revertMarkerJson(arena, "session-apply", 1, "revert", 1_700_000_000_020);
    const history_after_revert = try std.mem.concat(arena, u8, &.{ record, "\n", marker, "\n" });
    try expectHistory(&workspace, history_after_apply);
    try expectCanonical(&workspace, "src/main.zig", revert_resolve_provenance);
    try expectSnapshot(&workspace, "src/main.zig", after);
    try expectArchiveRead(&workspace, archive, before);
    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_020, .monotonic_ms = 2 });
    try workspace.expectWrite(.{ .path = "src/main.zig", .bytes = before, .provenance = "patch_session_revert", .intent = .source_mutation }, .{ .bytes_written = before.len });
    try workspace.expectWrite(.{ .path = patch_sessions.history_path_default, .bytes = history_after_revert, .provenance = "patch_session_history_append" }, .{ .bytes_written = history_after_revert.len });

    var revert_outcome = try patch_sessions.revert(std.testing.allocator, context, .{ .session_id = "session-apply", .apply = true });
    defer revert_outcome.deinit(std.testing.allocator);
    const revert_result = revert_outcome.ok;
    try std.testing.expect(revert_result.applied);
    try std.testing.expect(revert_result.safe_to_revert);
    try std.testing.expectEqual(@as(usize, 1), revert_result.files.len);
    try std.testing.expectEqual(patch_sessions.RevertAction.restore, revert_result.files[0].action);
    try std.testing.expectEqualStrings(archive, revert_result.files[0].preimage_content_path.?);
    try std.testing.expect(std.mem.indexOf(u8, revert_result.files[0].diff, "-    _ = 1;") != null);
    try std.testing.expectEqual(@as(usize, 1), revert_result.records.len);
    try std.testing.expectEqual(@as(u64, 1), revert_result.records[0].apply_seq);
    try workspace.verify();
    try clock.verify();
}

test "patch session apply records unchanged and created file identity shapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    const same = "const same = true;\n";
    const created = "const created = true;\n";
    const same_identity = try session_domain.identityFromBytes(arena, true, same);
    const missing_identity = try session_domain.identityFromBytes(arena, false, "");
    const expected = [_]patch_sessions.ExpectedPreimage{
        .{ .file = "src/same.zig", .identity = same_identity },
        .{ .file = "src/new.zig", .identity = missing_identity },
    };
    const archive = ".zigars-cache/patch-sessions/session-shapes/apply-1/1-src_new.zig.preimage";
    const record = try recordJson(arena, "session-shapes", 1, null, 1_700_000_000_030, &.{
        try fileEntryJson(arena, "src/same.zig", same, same, null),
        try fileEntryJson(arena, "src/new.zig", null, created, archive),
    });
    const expected_history = try std.mem.concat(arena, u8, &.{ "prior\n", record, "\n" });

    try expectCanonical(&workspace, "src/same.zig", resolve_provenance);
    try expectCanonical(&workspace, "src/new.zig", resolve_provenance);
    try expectSnapshot(&workspace, "src/same.zig", same);
    try expectSnapshot(&workspace, "src/new.zig", null);
    try expectSnapshot(&workspace, "src/same.zig", same);
    try expectSnapshot(&workspace, "src/new.zig", null);
    try expectHistory(&workspace, "prior");
    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_030, .monotonic_ms = 1 });
    try workspace.expectWrite(.{ .path = archive, .bytes = "", .provenance = "patch_session_preimage" }, .{ .bytes_written = 0 });
    try workspace.expectWrite(.{ .path = patch_sessions.history_path_default, .bytes = expected_history, .provenance = "patch_session_history_append" }, .{ .bytes_written = expected_history.len });
    try workspace.expectWrite(.{ .path = "src/new.zig", .bytes = created, .provenance = "patch_session_apply", .intent = .source_mutation }, .{ .bytes_written = created.len });

    var result = try patch_sessions.replacementSession(std.testing.allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
        .operation = .apply,
        .session_id = "session-shapes",
        .replacements = &.{
            .{ .file = "src/same.zig", .content = same },
            .{ .file = "src/new.zig", .content = created },
        },
        .expected_preimages = &expected,
        .apply = true,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.applied);
    try std.testing.expectEqual(@as(usize, 1), result.changed_file_count);
    try std.testing.expect(!result.files[0].changed);
    try std.testing.expect(result.files[1].changed);
    try workspace.verify();
    try clock.verify();
}

test "patch session apply reads its history before any write and fails cleanly" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    const before = "const value = 1;\n";
    const after = "const value = 2;\n";
    var before_identity = try session_domain.identityFromBytes(std.testing.allocator, true, before);
    defer before_identity.deinit(std.testing.allocator);
    const expected = [_]patch_sessions.ExpectedPreimage{.{ .file = "src/main.zig", .identity = before_identity }};

    try expectCanonical(&workspace, "src/main.zig", resolve_provenance);
    try expectSnapshot(&workspace, "src/main.zig", before);
    try expectSnapshot(&workspace, "src/main.zig", before);
    try workspace.expectReadError(.{
        .path = patch_sessions.history_path_default,
        .max_bytes = patch_sessions.history_max_bytes,
        .provenance = "patch_session_history_read",
    }, error.AccessDenied);

    try std.testing.expectError(error.AccessDenied, patch_sessions.replacementSession(std.testing.allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
        .operation = .apply,
        .session_id = "session-history-error",
        .replacements = &.{.{ .file = "src/main.zig", .content = after }},
        .expected_preimages = &expected,
        .apply = true,
    }));
    // Without a readable history the apply cannot record itself, so it writes nothing at all.
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "patch session revert deletes files created by the session" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    const created = "const created = true;\n";
    const record = try recordJson(arena, "session-created", 1, null, 1, &.{
        try fileEntryJson(arena, "src/new.zig", null, created, ".zigars-cache/patch-sessions/session-created/apply-1/0-src_new.zig.preimage"),
    });
    const history = try std.mem.concat(arena, u8, &.{ record, "\n" });
    const marker = try revertMarkerJson(arena, "session-created", 1, "revert", 1_700_000_000_060);
    const history_after_revert = try std.mem.concat(arena, u8, &.{ history, marker, "\n" });

    try expectHistory(&workspace, history);
    try expectCanonical(&workspace, "src/new.zig", revert_resolve_provenance);
    try expectSnapshot(&workspace, "src/new.zig", created);
    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_060, .monotonic_ms = 1 });
    try workspace.expectDelete(.{ .path = "src/new.zig", .missing_ok = true, .provenance = "patch_session_revert_delete" }, .{ .deleted = true });
    try workspace.expectWrite(.{ .path = patch_sessions.history_path_default, .bytes = history_after_revert, .provenance = "patch_session_history_append" }, .{ .bytes_written = history_after_revert.len });

    var outcome = try patch_sessions.revert(std.testing.allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
        .session_id = "session-created",
        .apply = true,
    });
    defer outcome.deinit(std.testing.allocator);
    try std.testing.expect(outcome.ok.applied);
    try std.testing.expect(outcome.ok.files[0].would_delete);
    try std.testing.expectEqual(patch_sessions.RevertAction.delete, outcome.ok.files[0].action);
    try std.testing.expectEqual(@as(usize, 1), workspace.deleteCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "patch session revert reports unknown and already reverted sessions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = (EditingPorts{ .workspace = &workspace, .clock = &clock }).context();

    const other = try recordJson(arena, "other", 1, null, 1, &.{});
    try expectHistory(&workspace, try std.mem.concat(arena, u8, &.{ other, "\n" }));
    var missing = try patch_sessions.revert(std.testing.allocator, context, .{ .session_id = "missing-session" });
    defer missing.deinit(std.testing.allocator);
    try std.testing.expectEqual(patch_sessions.RevertFailure.not_found, missing.err);

    // No history file at all is the same: nothing to revert.
    try expectHistory(&workspace, null);
    var no_history = try patch_sessions.revert(std.testing.allocator, context, .{ .session_id = "missing-session" });
    defer no_history.deinit(std.testing.allocator);
    try std.testing.expectEqual(patch_sessions.RevertFailure.not_found, no_history.err);

    const record = try recordJson(arena, "closed", 1, null, 1, &.{});
    const marker = try revertMarkerJson(arena, "closed", 1, "revert", 2);
    try expectHistory(&workspace, try std.mem.concat(arena, u8, &.{ record, "\n", marker, "\n" }));
    var closed = try patch_sessions.revert(std.testing.allocator, context, .{ .session_id = "closed", .apply = true });
    defer closed.deinit(std.testing.allocator);
    try std.testing.expectEqual(patch_sessions.RevertFailure.already_reverted, closed.err);

    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "patch session revert refuses session records it cannot read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    const bad_history = try std.fmt.allocPrint(
        arena,
        "{{\"kind\":\"zigars_patch_session_record\",\"schema_version\":1,\"session_id\":\"bad-history\",\"apply_seq\":1,\"goal\":null,\"recorded_unix_ms\":1,\"files\":[{s},{{\"file\":\"src/bad.zig\",\"preimage_identity\":null,\"updated_identity\":{{\"exists\":true,\"bytes\":0,\"sha256\":null}},\"preimage_content_path\":null}}]}}\n",
        .{try fileEntryJson(arena, "src/ok.zig", null, "const ok = true;\n", null)},
    );
    try expectHistory(&workspace, bad_history);

    try std.testing.expectError(error.CorruptSessionHistory, patch_sessions.revert(std.testing.allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
        .session_id = "bad-history",
        .apply = true,
    }));
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "patch session revert propagates archive read failures without writing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    const before = "const value = 1;\n";
    const after = "const value = 2;\n";
    const archive = ".zigars-cache/patch-sessions/revert-read-error/apply-1/1-src_b.zig.preimage";
    const record = try recordJson(arena, "revert-read-error", 1, null, 1, &.{
        try fileEntryJson(arena, "src/a.zig", null, after, null),
        try fileEntryJson(arena, "src/b.zig", before, after, archive),
    });
    try expectHistory(&workspace, try std.mem.concat(arena, u8, &.{ record, "\n" }));
    try expectCanonical(&workspace, "src/a.zig", revert_resolve_provenance);
    try expectSnapshot(&workspace, "src/a.zig", after);
    try expectCanonical(&workspace, "src/b.zig", revert_resolve_provenance);
    try expectSnapshot(&workspace, "src/b.zig", after);
    try workspace.expectReadError(.{ .path = archive, .max_bytes = patch_sessions.max_session_file_bytes, .provenance = "patch_session_revert_preimage" }, error.AccessDenied);

    try std.testing.expectError(error.AccessDenied, patch_sessions.revert(std.testing.allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
        .session_id = "revert-read-error",
        .apply = true,
    }));
    // The created file a.zig was planned for deletion, but nothing runs until the whole plan holds.
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try std.testing.expectEqual(@as(usize, 0), workspace.deleteCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "patch session validate composes typed validation result" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_020, .monotonic_ms = 1 });
    try workspace.expectReadError(.{
        .path = validation.history_path_default,
        .max_bytes = validation.history_max_bytes,
        .provenance = "zigars_validation_run history preimage",
    }, error.FileNotFound);

    var outcome = try patch_sessions.validate(std.testing.allocator, (ValidationPorts{ .command = &command, .workspace = &workspace, .clock = &clock }).context(), .{
        .plan = .{ .mode = "quick", .changed_paths = &.{"notes.txt"} },
        .apply = false,
    });
    defer outcome.deinit(std.testing.allocator);
    const report = outcome.ok;

    // Quick mode over a non-Zig file runs no command, which validates nothing:
    // the report says so instead of passing.
    try std.testing.expect(!report.ok);
    try std.testing.expect(report.no_evidence);
    try std.testing.expect(!report.history_applied);
    try std.testing.expect(report.requires_apply_for_history);
    try std.testing.expect(report.skipped_phases.len >= 1);
    try workspace.verify();
    try command.verify();
    try clock.verify();
}

test "patch session create and replacement paths tolerate allocation failures" {
    var fail_index: usize = 0;
    while (fail_index < 96) : (fail_index += 1) {
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
            defer workspace.deinit();
            var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
            defer clock.deinit();

            try expectCanonical(&workspace, "src/missing.zig", resolve_provenance);
            try workspace.expectReadError(.{
                .path = "src/missing.zig",
                .max_bytes = patch_sessions.max_session_file_bytes,
                .provenance = "patch_session_snapshot",
            }, error.AccessDenied);
            try expectCanonical(&workspace, "src/a.zig", resolve_provenance);
            try expectSnapshot(&workspace, "src/a.zig", "const a = 1;\n");

            if (patch_sessions.create(allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
                .session_id = "oom-create",
                .goal = "capture",
                .paths = &.{ "src/missing.zig", "src/a.zig" },
            })) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
            defer workspace.deinit();
            var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
            defer clock.deinit();

            var strings = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer strings.deinit();
            const before = "const before = 1;\n";
            const after = "const before = 2;\n";
            const archive = ".zigars-cache/patch-sessions/oom-replace/apply-1/0-src_main.zig.preimage";
            const before_identity = try session_domain.identityFromBytes(strings.allocator(), true, before);
            const expected = [_]patch_sessions.ExpectedPreimage{.{ .file = "src/main.zig", .identity = before_identity }};
            const record = try recordJson(strings.allocator(), "oom-replace", 1, "replace", 1_700_000_000_050, &.{try fileEntryJson(strings.allocator(), "src/main.zig", before, after, archive)});
            const expected_history = try std.mem.concat(strings.allocator(), u8, &.{ record, "\n" });

            try expectCanonical(&workspace, "src/main.zig", resolve_provenance);
            try expectSnapshot(&workspace, "src/main.zig", before);
            try expectSnapshot(&workspace, "src/main.zig", before);
            try expectHistory(&workspace, null);
            try clock.pushInstant(.{ .unix_ms = 1_700_000_000_050, .monotonic_ms = 1 });
            try workspace.expectWrite(.{ .path = archive, .bytes = before, .provenance = "patch_session_preimage" }, .{ .bytes_written = before.len });
            try workspace.expectWrite(.{ .path = patch_sessions.history_path_default, .bytes = expected_history, .provenance = "patch_session_history_append" }, .{ .bytes_written = expected_history.len });
            try workspace.expectWrite(.{ .path = "src/main.zig", .bytes = after, .provenance = "patch_session_apply", .intent = .source_mutation }, .{ .bytes_written = after.len });

            if (patch_sessions.replacementSession(allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
                .operation = .apply,
                .session_id = "oom-replace",
                .goal = "replace",
                .replacements = &.{.{ .file = "src/main.zig", .content = after }},
                .expected_preimages = &expected,
                .apply = true,
            })) |result| {
                var owned = result;
                owned.deinit(allocator);
                // A completed apply always wrote archive, history, and source.
                try std.testing.expectEqual(@as(usize, 3), workspace.writeCalls().len);
            } else |err| {
                try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
                // Every allocation happens before the first write, so an
                // allocation failure never leaves a partial apply behind.
                try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
            }
        }
    }
}

test "patch session revert tolerates allocation failures" {
    var fail_index: usize = 0;
    while (fail_index < 512) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer backing.deinit();
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
        defer workspace.deinit();
        var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
        defer clock.deinit();

        var strings = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer strings.deinit();
        const before = "const value = 1;\n";
        const after = "const value = 2;\n";
        const archive = ".zigars-cache/patch-sessions/oom-revert/apply-1/0-src_main.zig.preimage";
        const record = try recordJson(strings.allocator(), "oom-revert", 1, "revert", 1, &.{try fileEntryJson(strings.allocator(), "src/main.zig", before, after, archive)});

        try expectHistory(&workspace, try std.mem.concat(strings.allocator(), u8, &.{ record, "\n" }));
        try expectCanonical(&workspace, "src/main.zig", revert_resolve_provenance);
        try expectSnapshot(&workspace, "src/main.zig", after);
        try expectArchiveRead(&workspace, archive, before);

        if (patch_sessions.revert(allocator, (EditingPorts{ .workspace = &workspace, .clock = &clock }).context(), .{
            .session_id = "oom-revert",
        })) |outcome| {
            var owned = outcome;
            owned.deinit(allocator);
        } else |err| try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
    }
}

/// In-memory workspace rooted at `/repo` for end-to-end patch-session
/// scenarios. It resolves paths the way the real store does: `.` and `..` are
/// folded, a path that leaves the root is refused, and each `links` entry
/// redirects an alias prefix to its canonical target, as a symlink would.
/// Writes and deletes can be made to fail to exercise rollback.
const MemoryWorkspace = struct {
    allocator: std.mem.Allocator,
    files: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    links: []const Link = &.{},
    /// Canonical path whose writes and deletes fail with AccessDenied.
    fail_path: ?[]const u8 = null,
    /// When set, this many more writes or deletes succeed and every later one
    /// fails with AccessDenied.
    writes_left: ?usize = null,

    const root = "/repo";

    /// A symlink: `alias` and everything below it resolve under `target`.
    const Link = struct {
        alias: []const u8,
        target: []const u8,
    };

    const vtable = ports.WorkspaceStore.VTable{
        .resolve = resolve,
        .read = read,
        .write = write,
        .delete = delete,
    };

    fn init(allocator: std.mem.Allocator) MemoryWorkspace {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *MemoryWorkspace) void {
        for (self.files.keys(), self.files.values()) |path, bytes| {
            self.allocator.free(path);
            self.allocator.free(bytes);
        }
        self.files.deinit(self.allocator);
        self.* = undefined;
    }

    fn port(self: *MemoryWorkspace) ports.WorkspaceStore {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Stores `bytes` at canonical path `path`.
    fn set(self: *MemoryWorkspace, path: []const u8, bytes: []const u8) std.mem.Allocator.Error!void {
        const owned = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(owned);
        if (self.files.getPtr(path)) |slot| {
            self.allocator.free(slot.*);
            slot.* = owned;
            return;
        }
        const key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key);
        try self.files.put(self.allocator, key, owned);
    }

    /// Content at canonical path `path`, or null when there is no such file.
    fn get(self: *const MemoryWorkspace, path: []const u8) ?[]const u8 {
        return self.files.get(path);
    }

    /// Removes the file at canonical path `path`; false when there was none.
    fn remove(self: *MemoryWorkspace, path: []const u8) bool {
        const entry = self.files.fetchOrderedRemove(path) orelse return false;
        self.allocator.free(entry.key);
        self.allocator.free(entry.value);
        return true;
    }

    /// Canonical workspace-relative form of `path`, as the real store's
    /// realpath-based resolution would produce it. Caller owns the result.
    fn canonical(self: *const MemoryWorkspace, allocator: std.mem.Allocator, path: []const u8) ports.PortError![]u8 {
        if (path.len == 0) return error.EmptyPath;
        var rest = path;
        if (std.mem.startsWith(u8, rest, "/")) {
            if (!std.mem.startsWith(u8, rest, root) or (rest.len > root.len and rest[root.len] != '/')) return error.PathOutsideWorkspace;
            rest = rest[root.len..];
        }
        var parts: [64][]const u8 = undefined;
        var count: usize = 0;
        var components = std.mem.tokenizeScalar(u8, rest, '/');
        while (components.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (count == 0) return error.PathOutsideWorkspace;
                count -= 1;
                continue;
            }
            if (count == parts.len) return error.InvalidRequest;
            parts[count] = part;
            count += 1;
        }
        const joined = try std.mem.join(allocator, "/", parts[0..count]);
        for (self.links) |link| {
            const tail: []const u8 = if (std.mem.eql(u8, joined, link.alias))
                ""
            else if (std.mem.startsWith(u8, joined, link.alias) and joined.len > link.alias.len and joined[link.alias.len] == '/')
                joined[link.alias.len..]
            else
                continue;
            defer allocator.free(joined);
            return std.mem.concat(allocator, u8, &.{ link.target, tail });
        }
        return joined;
    }

    /// Fails a write or delete of `relative` when the test asked for that.
    fn mutationAllowed(self: *MemoryWorkspace, relative: []const u8) ports.PortError!void {
        if (self.fail_path) |path| if (std.mem.eql(u8, path, relative)) return error.AccessDenied;
        if (self.writes_left) |*left| {
            if (left.* == 0) return error.AccessDenied;
            left.* -= 1;
        }
    }

    fn resolve(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceResolveRequest) ports.PortError!ports.WorkspaceResolveResult {
        const self: *MemoryWorkspace = @ptrCast(@alignCast(ptr));
        const relative = try self.canonical(allocator, request.path);
        defer allocator.free(relative);
        const absolute = if (relative.len == 0) try allocator.dupe(u8, root) else try std.mem.concat(allocator, u8, &.{ root, "/", relative });
        return .{ .path = absolute, .owns_path = true };
    }

    fn read(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const self: *MemoryWorkspace = @ptrCast(@alignCast(ptr));
        const relative = try self.canonical(allocator, request.path);
        defer allocator.free(relative);
        const bytes = self.files.get(relative) orelse return error.FileNotFound;
        if (request.max_bytes) |limit| if (bytes.len > limit) return error.StreamTooLong;
        return .{ .bytes = try allocator.dupe(u8, bytes), .owns_bytes = true };
    }

    fn write(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self: *MemoryWorkspace = @ptrCast(@alignCast(ptr));
        const relative = try self.canonical(self.allocator, request.path);
        defer self.allocator.free(relative);
        try self.mutationAllowed(relative);
        try self.set(relative, request.bytes);
        return .{ .bytes_written = request.bytes.len };
    }

    fn delete(ptr: *anyopaque, request: ports.WorkspaceDeleteRequest) ports.PortError!ports.WorkspaceDeleteResult {
        const self: *MemoryWorkspace = @ptrCast(@alignCast(ptr));
        const relative = try self.canonical(self.allocator, request.path);
        defer self.allocator.free(relative);
        try self.mutationAllowed(relative);
        const deleted = self.remove(relative);
        if (!deleted and !request.missing_ok) return error.FileNotFound;
        return .{ .deleted = deleted };
    }
};

/// Clock whose every reading is one millisecond after the previous one.
const TestClock = struct {
    unix_ms: i64 = 1_700_000_000_000,

    const vtable = ports.ClockAndIds.VTable{ .now = now, .nextId = nextId };

    fn port(self: *TestClock) ports.ClockAndIds {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn now(ptr: *anyopaque) ports.PortError!ports.Instant {
        const self: *TestClock = @ptrCast(@alignCast(ptr));
        self.unix_ms += 1;
        return .{ .unix_ms = self.unix_ms, .monotonic_ms = @intCast(self.unix_ms) };
    }

    fn nextId(_: *anyopaque, _: std.mem.Allocator, _: ports.IdRequest) ports.PortError![]const u8 {
        return error.UnexpectedCall;
    }
};

/// Editing context over an in-memory workspace.
fn memoryContext(workspace: *MemoryWorkspace, clock: *TestClock) app_context.EditingContext {
    return .{
        .workspace = .{ .root = MemoryWorkspace.root, .cache_root = MemoryWorkspace.root ++ "/.zigars-cache" },
        .workspace_store = workspace.port(),
        .clock_and_ids = clock.port(),
    };
}

/// Previews `replacements`, then applies them with the preview's expected
/// preimages, the way a client does. Caller owns the apply result.
fn applyReplacements(context: app_context.EditingContext, session_id: []const u8, replacements: []const patch_sessions.Replacement) !patch_sessions.ReplacementResult {
    const allocator = std.testing.allocator;
    var preview = try patch_sessions.replacementSession(allocator, context, .{
        .operation = .preview,
        .session_id = session_id,
        .replacements = replacements,
        .apply = false,
    });
    defer preview.deinit(allocator);
    return patch_sessions.replacementSession(allocator, context, .{
        .operation = .apply,
        .session_id = session_id,
        .replacements = replacements,
        .expected_preimages = preview.expected_preimages,
        .apply = true,
    });
}

/// Applies `replacements` and expects the apply to have written.
fn expectApplied(context: app_context.EditingContext, session_id: []const u8, replacements: []const patch_sessions.Replacement) !void {
    var result = try applyReplacements(context, session_id, replacements);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.applied);
}

/// Runs a revert and returns its outcome. Caller owns it.
fn revertSession(context: app_context.EditingContext, session_id: []const u8, apply: bool) !patch_sessions.RevertOutcome {
    return patch_sessions.revert(std.testing.allocator, context, .{ .session_id = session_id, .apply = apply });
}

/// Asserts the content at canonical path `path`; null means the file must not exist.
fn expectFile(workspace: *const MemoryWorkspace, path: []const u8, expected: ?[]const u8) !void {
    if (expected) |bytes| {
        const actual = workspace.get(path) orelse return error.TestExpectedFile;
        try std.testing.expectEqualStrings(bytes, actual);
    } else {
        try std.testing.expect(workspace.get(path) == null);
    }
}

test "patch session revert refuses a record the server did not write" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const vendor = "pub const dep = 1;\n";
    const secret = "const secret = 42;\n";
    const git_config = "[core]\n";
    const build = "pub fn build() void {}\n";
    const main = "const main = 1;\n";
    try workspace.set("vendor/dep.zig", vendor);
    try workspace.set("src/secret.zig", secret);
    try workspace.set(".git/config", git_config);
    try workspace.set("build.zig", build);
    try workspace.set("src/main.zig", main);

    // A record that zigars never wrote (planted in the history file): it asks
    // to overwrite a vendored file and a source file with another file's
    // bytes, and to delete VCS metadata and the build script.
    const forged = try recordJson(arena, "forged", 1, null, 1, &.{
        try fileEntryJson(arena, "vendor/dep.zig", secret, vendor, "src/secret.zig"),
        try fileEntryJson(arena, ".git/config", null, git_config, null),
        try fileEntryJson(arena, "src/main.zig", secret, main, "src/secret.zig"),
        try fileEntryJson(arena, "src/../build.zig", null, build, null),
    });
    try workspace.set(patch_sessions.history_path_default, try std.mem.concat(arena, u8, &.{ forged, "\n" }));

    var preview = try revertSession(context, "forged", false);
    defer preview.deinit(std.testing.allocator);
    try std.testing.expect(!preview.ok.safe_to_revert);
    const reasons = [_][]const u8{ "edit_policy_blocked", "edit_policy_blocked", "archive_path_mismatch", "path_not_canonical" };
    try std.testing.expectEqual(reasons.len, preview.ok.files.len);
    for (reasons, preview.ok.files) |reason, file| {
        try std.testing.expect(!file.safe_to_revert);
        try std.testing.expectEqualStrings(reason, file.blocked_reason.?);
    }

    var applied = try revertSession(context, "forged", true);
    defer applied.deinit(std.testing.allocator);
    try std.testing.expect(!applied.ok.applied);
    try expectFile(&workspace, "vendor/dep.zig", vendor);
    try expectFile(&workspace, ".git/config", git_config);
    try expectFile(&workspace, "src/main.zig", main);
    try expectFile(&workspace, "build.zig", build);
}

test "patch session revert verifies archived preimage bytes before restoring" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    const v1 = "const v = 1;\n";
    const v2 = "const v = 2;\n";
    const archive = ".zigars-cache/patch-sessions/tamper/apply-1/0-src_a.zig.preimage";
    try workspace.set("src/a.zig", v1);
    try expectApplied(context, "tamper", &.{.{ .file = "src/a.zig", .content = v2 }});
    try expectFile(&workspace, archive, v1);

    // Same length, different bytes: only the hash tells them apart.
    try workspace.set(archive, "const s = 9;\n");
    var tampered = try revertSession(context, "tamper", true);
    defer tampered.deinit(std.testing.allocator);
    try std.testing.expect(!tampered.ok.applied);
    try std.testing.expect(!tampered.ok.safe_to_revert);
    try std.testing.expectEqualStrings("archive_mismatch", tampered.ok.files[0].blocked_reason.?);
    try expectFile(&workspace, "src/a.zig", v2);

    _ = workspace.remove(archive);
    var missing = try revertSession(context, "tamper", true);
    defer missing.deinit(std.testing.allocator);
    try std.testing.expect(!missing.ok.applied);
    try std.testing.expectEqualStrings("archive_missing", missing.ok.files[0].blocked_reason.?);
    try expectFile(&workspace, "src/a.zig", v2);

    // With the genuine archive back, the same revert goes through.
    try workspace.set(archive, v1);
    var restored = try revertSession(context, "tamper", true);
    defer restored.deinit(std.testing.allocator);
    try std.testing.expect(restored.ok.applied);
    try expectFile(&workspace, "src/a.zig", v1);
}

test "patch session revert refuses files edited after the apply" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    try workspace.set("src/a.zig", "const a = 1;\n");
    try workspace.set("src/b.zig", "const b = 1;\n");
    try expectApplied(context, "later-edit", &.{
        .{ .file = "src/a.zig", .content = "const a = 2;\n" },
        .{ .file = "src/b.zig", .content = "const b = 2;\n" },
    });
    try workspace.set("src/b.zig", "const b = 3; // edited by hand\n");

    var outcome = try revertSession(context, "later-edit", true);
    defer outcome.deinit(std.testing.allocator);
    try std.testing.expect(!outcome.ok.applied);
    try std.testing.expect(!outcome.ok.safe_to_revert);
    try std.testing.expect(outcome.ok.files[0].safe_to_revert);
    try std.testing.expectEqualStrings("current_content_differs", outcome.ok.files[1].blocked_reason.?);
    // Neither file is touched, not even the one that could be restored on its own.
    try expectFile(&workspace, "src/a.zig", "const a = 2;\n");
    try expectFile(&workspace, "src/b.zig", "const b = 3; // edited by hand\n");
}

test "patch session revert of a session with an unchanged file agrees between preview and apply" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    try workspace.set("src/a.zig", "const a = 1;\n");
    try workspace.set("src/same.zig", "const same = 1;\n");
    try workspace.set("src/b.zig", "const b = 1;\n");
    try expectApplied(context, "with-unchanged", &.{
        .{ .file = "src/a.zig", .content = "const a = 2;\n" },
        .{ .file = "src/same.zig", .content = "const same = 1;\n" },
        .{ .file = "src/b.zig", .content = "const b = 2;\n" },
    });

    var preview = try revertSession(context, "with-unchanged", false);
    defer preview.deinit(std.testing.allocator);
    try std.testing.expect(preview.ok.safe_to_revert);
    try std.testing.expectEqual(@as(usize, 3), preview.ok.files.len);
    try std.testing.expectEqual(patch_sessions.RevertAction.restore, preview.ok.files[0].action);
    try std.testing.expectEqual(patch_sessions.RevertAction.none, preview.ok.files[1].action);
    try std.testing.expectEqual(patch_sessions.RevertAction.restore, preview.ok.files[2].action);

    var applied = try revertSession(context, "with-unchanged", true);
    defer applied.deinit(std.testing.allocator);
    try std.testing.expect(applied.ok.applied);
    try expectFile(&workspace, "src/a.zig", "const a = 1;\n");
    try expectFile(&workspace, "src/same.zig", "const same = 1;\n");
    try expectFile(&workspace, "src/b.zig", "const b = 1;\n");

    var again = try revertSession(context, "with-unchanged", true);
    defer again.deinit(std.testing.allocator);
    try std.testing.expectEqual(patch_sessions.RevertFailure.already_reverted, again.err);
}

test "patch session apply rolls back written files when a later write fails" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    try workspace.set("src/a.zig", "const a = 1;\n");
    try workspace.set("src/b.zig", "const b = 1;\n");
    workspace.fail_path = "src/b.zig";
    try std.testing.expectError(error.AccessDenied, applyReplacements(context, "rolled-back", &.{
        .{ .file = "src/a.zig", .content = "const a = 2;\n" },
        .{ .file = "src/b.zig", .content = "const b = 2;\n" },
    }));
    try expectFile(&workspace, "src/a.zig", "const a = 1;\n");
    try expectFile(&workspace, "src/b.zig", "const b = 1;\n");

    // The apply recorded itself before writing and closed the record after
    // its rollback, so there is nothing left to revert.
    const history = workspace.get(patch_sessions.history_path_default).?;
    try std.testing.expect(std.mem.indexOf(u8, history, "\"kind\":\"zigars_patch_session_record\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, history, "\"reason\":\"apply_rolled_back\"") != null);
    workspace.fail_path = null;
    var outcome = try revertSession(context, "rolled-back", true);
    defer outcome.deinit(std.testing.allocator);
    try std.testing.expectEqual(patch_sessions.RevertFailure.already_reverted, outcome.err);
}

test "patch session apply that cannot roll back leaves a record revert finishes" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    try workspace.set("src/a.zig", "const a = 1;\n");
    try workspace.set("src/b.zig", "const b = 1;\n");
    // Two preimage archives, the history record, and a.zig succeed; the write
    // of b.zig fails, and so does the rollback of a.zig.
    workspace.writes_left = 4;
    try std.testing.expectError(error.PatchSessionPartiallyApplied, applyReplacements(context, "half-applied", &.{
        .{ .file = "src/a.zig", .content = "const a = 2;\n" },
        .{ .file = "src/b.zig", .content = "const b = 2;\n" },
    }));
    try expectFile(&workspace, "src/a.zig", "const a = 2;\n");
    try expectFile(&workspace, "src/b.zig", "const b = 1;\n");

    workspace.writes_left = null;
    var preview = try revertSession(context, "half-applied", false);
    defer preview.deinit(std.testing.allocator);
    try std.testing.expect(preview.ok.safe_to_revert);
    try std.testing.expectEqual(patch_sessions.RevertAction.restore, preview.ok.files[0].action);
    try std.testing.expectEqual(patch_sessions.RevertAction.none, preview.ok.files[1].action);

    var applied = try revertSession(context, "half-applied", true);
    defer applied.deinit(std.testing.allocator);
    try std.testing.expect(applied.ok.applied);
    try expectFile(&workspace, "src/a.zig", "const a = 1;\n");
    try expectFile(&workspace, "src/b.zig", "const b = 1;\n");
}

test "patch session revert undoes every apply of a reused session id, newest first" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    try workspace.set("src/a.zig", "const v = 1;\n");
    try workspace.set("src/b.zig", "const w = 1;\n");
    try expectApplied(context, "reused", &.{.{ .file = "src/a.zig", .content = "const v = 2;\n" }});
    try expectApplied(context, "reused", &.{
        .{ .file = "src/a.zig", .content = "const v = 3;\n" },
        .{ .file = "src/b.zig", .content = "const w = 2;\n" },
    });
    // Each apply keeps its own preimages; the second did not overwrite the first's.
    try expectFile(&workspace, ".zigars-cache/patch-sessions/reused/apply-1/0-src_a.zig.preimage", "const v = 1;\n");
    try expectFile(&workspace, ".zigars-cache/patch-sessions/reused/apply-2/0-src_a.zig.preimage", "const v = 2;\n");

    var preview = try revertSession(context, "reused", false);
    defer preview.deinit(std.testing.allocator);
    try std.testing.expect(preview.ok.safe_to_revert);
    try std.testing.expectEqual(@as(usize, 2), preview.ok.records.len);
    try std.testing.expectEqual(@as(u64, 2), preview.ok.records[0].apply_seq);
    try std.testing.expectEqual(@as(u64, 1), preview.ok.records[1].apply_seq);
    try std.testing.expectEqual(@as(usize, 0), preview.ok.remaining_records);

    var applied = try revertSession(context, "reused", true);
    defer applied.deinit(std.testing.allocator);
    try std.testing.expect(applied.ok.applied);
    try expectFile(&workspace, "src/a.zig", "const v = 1;\n");
    try expectFile(&workspace, "src/b.zig", "const w = 1;\n");

    var again = try revertSession(context, "reused", true);
    defer again.deinit(std.testing.allocator);
    try std.testing.expectEqual(patch_sessions.RevertFailure.already_reverted, again.err);

    // A third apply under the same id gets a fresh number and stays revertible.
    try expectApplied(context, "reused", &.{.{ .file = "src/a.zig", .content = "const v = 4;\n" }});
    try expectFile(&workspace, ".zigars-cache/patch-sessions/reused/apply-3/0-src_a.zig.preimage", "const v = 1;\n");
    var third = try revertSession(context, "reused", true);
    defer third.deinit(std.testing.allocator);
    try std.testing.expect(third.ok.applied);
    try expectFile(&workspace, "src/a.zig", "const v = 1;\n");
}

test "patch session revert keeps an older apply that can no longer be undone" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    try workspace.set("src/a.zig", "const v = 1;\n");
    try expectApplied(context, "stacked", &.{.{ .file = "src/a.zig", .content = "const v = 2;\n" }});
    try expectApplied(context, "stacked", &.{.{ .file = "src/a.zig", .content = "const v = 3;\n" }});
    _ = workspace.remove(".zigars-cache/patch-sessions/stacked/apply-1/0-src_a.zig.preimage");

    // The newer apply is undone; the older one, whose archive is gone, stays.
    var outcome = try revertSession(context, "stacked", true);
    defer outcome.deinit(std.testing.allocator);
    try std.testing.expect(outcome.ok.applied);
    try std.testing.expectEqual(@as(usize, 1), outcome.ok.remaining_records);
    try std.testing.expectEqualStrings("archive_missing", outcome.ok.remaining_reason.?);
    try std.testing.expectEqualStrings("src/a.zig", outcome.ok.remaining_file.?);
    try expectFile(&workspace, "src/a.zig", "const v = 2;\n");
}

test "patch session refuses two edits that reach the same file" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    workspace.links = &.{.{ .alias = "src/alias.zig", .target = "src/a.zig" }};
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    try workspace.set("src/a.zig", "const a = 1;\n");
    const spellings = [_][]const u8{ "./src/a.zig", "src/../src/a.zig", "src/alias.zig", "/repo/src/a.zig" };
    for (spellings) |other| {
        try std.testing.expectError(error.DuplicateEditTarget, patch_sessions.replacementSession(std.testing.allocator, context, .{
            .operation = .apply,
            .session_id = "duplicate",
            .replacements = &.{
                .{ .file = "src/a.zig", .content = "const a = 2;\n" },
                .{ .file = other, .content = "const a = 3;\n" },
            },
            .apply = true,
        }));
    }
    try expectFile(&workspace, "src/a.zig", "const a = 1;\n");
    try std.testing.expectEqual(@as(usize, 1), workspace.files.count());
}

test "patch session ids that are not a single safe path component are refused" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    try workspace.set("src/a.zig", "const a = 1;\n");
    const bad_ids = [_][]const u8{ "../../src/planted", "a/b", "..", ".", "", "x\\y" };
    for (bad_ids) |id| {
        try std.testing.expectError(error.InvalidSessionId, patch_sessions.create(std.testing.allocator, context, .{ .session_id = id, .paths = &.{"src/a.zig"} }));
        try std.testing.expectError(error.InvalidSessionId, applyReplacements(context, id, &.{.{ .file = "src/a.zig", .content = "const a = 2;\n" }}));
        try std.testing.expectError(error.InvalidSessionId, revertSession(context, id, true));
    }
    try expectFile(&workspace, "src/a.zig", "const a = 1;\n");
    try std.testing.expectEqual(@as(usize, 1), workspace.files.count());
}

test "patch session policy applies to the canonical path and blocks VCS metadata" {
    var workspace = MemoryWorkspace.init(std.testing.allocator);
    defer workspace.deinit();
    workspace.links = &.{.{ .alias = "v", .target = "vendor" }};
    var clock: TestClock = .{};
    const context = memoryContext(&workspace, &clock);

    try workspace.set(".git/hooks/pre-commit", "#!/bin/sh\n");
    try workspace.set("vendor/lib/v.zig", "const v = 1;\n");
    try workspace.set("dist/d.zig", "const d = 1;\n");
    try workspace.set("coverage/c.zig", "const c = 1;\n");
    const cases = [_]struct { path: []const u8, canonical: []const u8, classification: []const u8 }{
        .{ .path = ".git/hooks/pre-commit", .canonical = ".git/hooks/pre-commit", .classification = "vcs_metadata" },
        .{ .path = "docs/../.git/config", .canonical = ".git/config", .classification = "vcs_metadata" },
        .{ .path = "v/lib/v.zig", .canonical = "vendor/lib/v.zig", .classification = "vendor" },
        .{ .path = "./dist/d.zig", .canonical = "dist/d.zig", .classification = "cache" },
        .{ .path = "src/../coverage/c.zig", .canonical = "coverage/c.zig", .classification = "cache" },
    };
    for (cases) |case| {
        var result = try applyReplacements(context, "policy", &.{.{ .file = case.path, .content = "planted\n" }});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.applied);
        try std.testing.expect(result.blocked);
        try std.testing.expectEqualStrings(case.canonical, result.files[0].file);
        try std.testing.expectEqualStrings(case.classification, result.files[0].policy.classification);
        try std.testing.expect(!result.files[0].policy.direct_edit_allowed);
    }
    try expectFile(&workspace, ".git/hooks/pre-commit", "#!/bin/sh\n");
    try expectFile(&workspace, ".git/config", null);
    try expectFile(&workspace, "vendor/lib/v.zig", "const v = 1;\n");
    try expectFile(&workspace, "dist/d.zig", "const d = 1;\n");
    try expectFile(&workspace, "coverage/c.zig", "const c = 1;\n");
    try expectFile(&workspace, patch_sessions.history_path_default, null);
}
