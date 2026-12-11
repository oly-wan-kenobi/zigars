//! Focused editing workflows for file snapshots, replacements, renames, and formatting.
//!
//! Source-mutating entry points require explicit `apply=true`; preview results
//! own their returned JSON values.
const std = @import("std");

const app_context = @import("../../context.zig");
const core_commands = @import("../core/zig_commands.zig");
const ports = @import("../../ports.zig");
const patch_sessions = @import("patch_sessions.zig");
const path_policy = @import("../../../domain/editing/path_policy.zig");
const session_domain = @import("../../../domain/editing/patch_session.zig");
const source_edits = @import("../../../domain/editing/source_edits.zig");
const syntax_guard = @import("../../../domain/editing/syntax_guard.zig");

/// Schema version written into this module's structured payloads.
pub const schema_version = patch_sessions.schema_version;
/// Maximum session file bytes accepted by this workflow module.
pub const max_session_file_bytes = patch_sessions.max_session_file_bytes;
/// Shared replacement result type used by this workflow module.
pub const Replacement = patch_sessions.Replacement;

/// Carries byte range data across use case and port boundaries.
const ByteRange = struct {
    start: usize,
    end: usize,
};

/// Serializes generated file trace fields into an allocator-owned JSON value; allocation failures propagate.
pub fn generatedFileTraceValue(allocator: std.mem.Allocator, context: app_context.EditingContext, path: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const resolved = try context.workspace_store.resolve(allocator, .{ .path = path, .for_output = true, .provenance = "editing.generated_file_trace" });
    defer resolved.deinit(allocator);
    const rel = try workspaceRelative(allocator, context.workspace.root, resolved.path);
    defer allocator.free(rel);
    const policy = classifyPath(rel);
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_generated_file_trace" });
    try obj.put(allocator, "schema_version", .{ .integer = schema_version });
    try obj.put(allocator, "path", try ownedString(allocator, rel));
    try obj.put(allocator, "policy", try policyValue(allocator, policy));
    try obj.put(allocator, "evidence_source", .{ .string = "workspace_path_heuristics_and_zigars_generated_path_policy" });
    try obj.put(allocator, "confidence", try ownedString(allocator, policy.confidence));
    obj_owned = false;
    return .{ .object = obj };
}

/// Policy reported for a path the workspace sandbox refuses to resolve (it
/// escapes the root, is empty, or is unsafe on this platform). No editing
/// tool can reach such a path, so it is never editable.
const unresolvable_policy = path_policy.PathPolicy{
    .classification = "outside_workspace",
    .direct_edit_allowed = false,
    .reason = "path_not_resolvable_in_workspace",
    .route = "pass a path inside the workspace",
    .sources = &.{},
    .commands = &.{},
    .confidence = "high",
};

/// Classifies each path against edit policy and reports which are blocked for
/// direct editing, as an allocator-owned JSON value. Each path is resolved
/// through the workspace sandbox first and the policy is applied to its
/// canonical workspace-relative form (`canonical_path`), which is what the
/// editing tools act on: `./vendor/x.zig`, `src/../vendor/x.zig`, and a
/// symlink into `vendor/` are all reported as the vendored file they reach.
/// `allow_direct_edit` is true only when every path is editable; mutating
/// tools still require apply=true.
pub fn editPolicyCheckValue(allocator: std.mem.Allocator, context: app_context.EditingContext, paths: []const []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var checked = std.json.Array.init(allocator);
    var blocked = std.json.Array.init(allocator);
    var allow = true;
    for (paths) |path| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "path", try ownedString(allocator, path));
        const policy = if (patch_sessions.canonicalPath(allocator, context, path, "editing.edit_policy_check")) |canonical| policy: {
            defer allocator.free(canonical);
            try item.put(allocator, "canonical_path", try ownedString(allocator, canonical));
            break :policy classifyPath(canonical);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => policy: {
                try item.put(allocator, "canonical_path", .null);
                try item.put(allocator, "error", .{ .string = @errorName(err) });
                break :policy unresolvable_policy;
            },
        };
        if (!policy.direct_edit_allowed) {
            allow = false;
            try blocked.append(try ownedString(allocator, path));
        }
        try item.put(allocator, "policy", try policyValue(allocator, policy));
        try checked.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_edit_policy_check" });
    try obj.put(allocator, "schema_version", .{ .integer = schema_version });
    try obj.put(allocator, "allow_direct_edit", .{ .bool = allow });
    try obj.put(allocator, "checked", .{ .array = checked });
    try obj.put(allocator, "blocked_paths", .{ .array = blocked });
    try obj.put(allocator, "write_policy", .{ .string = "Direct source edits must avoid generated, cache, artifact, and vendored paths; mutating tools still require apply=true." });
    obj_owned = false;
    return .{ .object = obj };
}

/// Serializes generated route fields into an allocator-owned JSON value; allocation failures propagate.
pub fn generatedRouteValue(allocator: std.mem.Allocator, context: app_context.EditingContext, path: []const u8, goal: ?[]const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const resolved = try context.workspace_store.resolve(allocator, .{ .path = path, .for_output = true, .provenance = "editing.generated_route" });
    defer resolved.deinit(allocator);
    const rel = try workspaceRelative(allocator, context.workspace.root, resolved.path);
    defer allocator.free(rel);
    const policy = classifyPath(rel);
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_generated_route" });
    try obj.put(allocator, "schema_version", .{ .integer = schema_version });
    try obj.put(allocator, "path", try ownedString(allocator, rel));
    try obj.put(allocator, "goal", if (goal) |text| try ownedString(allocator, text) else .null);
    try obj.put(allocator, "policy", try policyValue(allocator, policy));
    try obj.put(allocator, "route", try ownedString(allocator, policy.route));
    try obj.put(allocator, "source_candidates", try stringArrayValue(allocator, policy.sources));
    try obj.put(allocator, "regeneration_commands", try stringArrayValue(allocator, policy.commands));
    try obj.put(allocator, "stop_condition", .{ .string = "Edit the source or dependency policy, regenerate the derived output, then validate the generated diff before release decisions." });
    obj_owned = false;
    return .{ .object = obj };
}

/// Serializes organize imports fields into an allocator-owned JSON value; allocation failures propagate.
/// The file must exist (`FileNotFound` otherwise; nothing is created). Only
/// complete single-line top-level import declarations move, each with its
/// doc comments; see `source_edits.organizeImports`.
pub fn organizeImportsValue(allocator: std.mem.Allocator, context: app_context.EditingContext, file: []const u8, apply: bool) !std.json.Value {
    const snap = try readExistingSource(allocator, context, file);
    defer snap.deinit(allocator);
    const updated = try source_edits.organizeImports(allocator, snap.bytes);
    defer allocator.free(updated);
    const edits = [_]PlannedEdit{snap.edit(updated)};
    return replacementSessionValue(allocator, context, "zig_organize_imports", &edits, apply, "organize top-level @import declarations", "Only complete single-line top-level `const name = @import(...)` declarations are sorted and deduplicated, each with its doc comments; multi-line, scoped, and computed imports are left in place.");
}

/// Serializes update imports fields into an allocator-owned JSON value; allocation failures propagate.
pub fn updateImportsValue(allocator: std.mem.Allocator, context: app_context.EditingContext, files: []const []const u8, old_import: []const u8, new_import: []const u8, apply: bool) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    // Every file must exist (`FileNotFound` otherwise); a file named twice,
    // under any spelling, is edited once. The snapshots stay alive until the
    // session value is built, because the planned edits borrow their bytes.
    var snapshots = std.ArrayList(FileSnapshot).empty;
    defer {
        for (snapshots.items) |snap| snap.deinit(allocator);
        snapshots.deinit(allocator);
    }
    var edits = std.ArrayList(PlannedEdit).empty;
    defer edits.deinit(allocator);
    for (files) |file| {
        const snap = try readExistingSource(allocator, context, file);
        if (plannedEditIndex(edits.items, snap.file) != null) {
            snap.deinit(allocator);
            continue;
        }
        {
            errdefer snap.deinit(allocator);
            try snapshots.append(allocator, snap);
        }
        try edits.append(allocator, snap.edit(try replaceImportText(allocator, snap.bytes, old_import, new_import)));
    }
    return replacementSessionValue(allocator, context, "zig_update_imports", edits.items, apply, "update @import paths", "Import updates are exact string replacements inside @import(\"...\") calls; semantic module moves still need validation.");
}

/// Serializes move decl fields into an allocator-owned JSON value; allocation failures propagate.
/// The moved text is the named top-level declaration with its own doc
/// comments and modifiers, taken from the parsed source, and nothing of its
/// neighbours. Source and target are compared by canonical path, so two
/// spellings of one file are refused (`SameSourceAndTarget`) before anything
/// is read. The source must exist (`FileNotFound`); the target may be new.
/// `DeclarationNotFound` means the source has no such top-level declaration.
pub fn moveDeclValue(allocator: std.mem.Allocator, context: app_context.EditingContext, source_file: []const u8, target_file: []const u8, name: []const u8, apply: bool) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const paths = try moveTargets(allocator, context, source_file, target_file);
    defer paths.deinit(allocator);
    const source = try readExistingAt(allocator, context, paths.source);
    defer source.deinit(allocator);
    const target = try readSnapshot(allocator, context, paths.target);
    defer target.deinit(allocator);
    const span = try source_edits.declarationSpan(allocator, source.bytes, name) orelse return error.DeclarationNotFound;
    const decl_text = std.mem.trim(u8, source.bytes[span.start..span.end], "\r\n");
    const source_updated = try source_edits.removeSpan(allocator, source.bytes, span);
    defer allocator.free(source_updated);
    const target_updated = try appendDeclText(allocator, target.bytes, decl_text);
    defer allocator.free(target_updated);
    var target_edit = target.edit(target_updated);
    target_edit.additive = true;
    const edits = [_]PlannedEdit{ source.edit(source_updated), target_edit };
    return replacementSessionValue(allocator, context, "zig_move_decl", &edits, apply, "move a top-level declaration between files", "The declaration moves with its own doc comments; references, imports, and visibility are not rewritten, so run semantic impact and compiler validation after applying.");
}

/// Serializes extract decl fields into an allocator-owned JSON value; allocation failures propagate.
/// Source and target are compared by canonical path (`SameSourceAndTarget`),
/// and the source must exist (`FileNotFound`); the target may be new.
pub fn extractDeclValue(allocator: std.mem.Allocator, context: app_context.EditingContext, file: []const u8, target_file: []const u8, start_line: usize, end_line: usize, apply: bool) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (start_line == 0 or end_line < start_line) return error.InvalidArguments;
    const paths = try moveTargets(allocator, context, file, target_file);
    defer paths.deinit(allocator);
    const source = try readExistingAt(allocator, context, paths.source);
    defer source.deinit(allocator);
    const target = try readSnapshot(allocator, context, paths.target);
    defer target.deinit(allocator);
    const range = lineRange(source.bytes, start_line, end_line) orelse return error.InvalidArguments;
    const extracted = std.mem.trim(u8, source.bytes[range.start..range.end], "\n");
    const source_updated = try concat3(allocator, source.bytes[0..range.start], "", source.bytes[range.end..]);
    defer allocator.free(source_updated);
    const target_updated = try appendDeclText(allocator, target.bytes, extracted);
    defer allocator.free(target_updated);
    var target_edit = target.edit(target_updated);
    target_edit.additive = true;
    const edits = [_]PlannedEdit{ source.edit(source_updated), target_edit };
    return replacementSessionValue(allocator, context, "zig_extract_decl", &edits, apply, "extract selected lines to a target file", "Extraction is text-range based and does not rewrite call sites or imports automatically.");
}

/// Canonical source and target of a move between two files.
const MoveTargets = struct {
    source: []const u8,
    target: []const u8,

    /// Releases both owned paths.
    fn deinit(self: MoveTargets, allocator: std.mem.Allocator) void {
        allocator.free(self.source);
        allocator.free(self.target);
    }
};

/// Resolves both ends of a move to canonical workspace-relative paths and
/// refuses a move onto the same file. Comparing canonical paths catches
/// `src/a.zig` against `./src/a.zig` or a symlink, which a same-file move
/// would otherwise turn into a duplicated declaration. Nothing is read.
fn moveTargets(allocator: std.mem.Allocator, context: app_context.EditingContext, source_file: []const u8, target_file: []const u8) !MoveTargets {
    const source = try patch_sessions.canonicalPath(allocator, context, source_file, "editing_workflow_resolve");
    errdefer allocator.free(source);
    const target = try patch_sessions.canonicalPath(allocator, context, target_file, "editing_workflow_resolve");
    errdefer allocator.free(target);
    if (std.mem.eql(u8, source, target)) return error.SameSourceAndTarget;
    return .{ .source = source, .target = target };
}

/// Formats `file` (or supplied `content`) and returns the diff as an
/// allocator-owned JSON value. `zig fmt` runs against a throwaway cache copy,
/// never the live file, so formatting has no write side effect on its own; the
/// real source is rewritten only when `apply` is set and edit policy allows it.
pub fn formatValue(allocator: std.mem.Allocator, context: app_context.CoreCommandContext, file: []const u8, content: ?[]const u8, apply: bool, timeout_ms: i64) !std.json.Value {
    const resolved = try context.workspace_store.resolve(allocator, .{ .path = file, .provenance = "editing.format" });
    defer resolved.deinit(allocator);
    const rel = try workspaceRelative(allocator, context.workspace.root, resolved.path);
    defer allocator.free(rel);
    const source = if (content) |bytes|
        ports.WorkspaceReadResult{ .bytes = bytes, .owns_bytes = false }
    else
        try context.workspace_store.read(allocator, .{
            .path = rel,
            .max_bytes = max_session_file_bytes,
            .provenance = "editing.format.read_source",
        });
    defer source.deinit(allocator);

    // Format an isolated copy under the cache rather than the live file: zig fmt
    // rewrites in place, and the source path is content-hashed so concurrent
    // format previews never share a preview file. The copy is deleted on return.
    const preview_name = try std.fmt.allocPrint(allocator, "{x:0>16}.zig", .{std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, rel), source.bytes)});
    defer allocator.free(preview_name);
    const preview_path = try std.fs.path.join(allocator, &.{ ".zigars-cache", "format-preview", preview_name });
    defer allocator.free(preview_path);
    _ = try context.workspace_store.write(.{
        .path = preview_path,
        .bytes = source.bytes,
        .provenance = "editing.format.preview.write_preview",
        .owner_only = true,
    });
    defer _ = context.workspace_store.delete(.{ .path = preview_path, .missing_ok = true, .provenance = "editing.format.preview.cleanup" }) catch {};
    const preview_abs = try context.workspace_store.resolve(allocator, .{ .path = preview_path, .for_output = true, .provenance = "editing.format.preview.resolve_preview" });
    defer preview_abs.deinit(allocator);
    const argv = [_][]const u8{ context.tool_paths.zig, "fmt", preview_abs.path };
    var fmt = try context.command_runner.run(allocator, .{
        .argv = &argv,
        .cwd = context.workspace.root,
        .timeout_ms = @intCast(@max(1, timeout_ms)),
        .max_stdout_bytes = core_commands.command_output_limit,
        .max_stderr_bytes = core_commands.command_output_limit,
        .provenance = "editing.format.preview.run",
    });
    defer fmt.deinit(allocator);
    if (fmt.effectiveTerm().failed() or fmt.timed_out) return commandResultValue(allocator, "zig fmt preview", &argv, context.workspace.root, timeout_ms, fmt);
    const formatted = try context.workspace_store.read(allocator, .{
        .path = preview_path,
        .max_bytes = max_session_file_bytes,
        .for_output = true,
        .provenance = "editing.format.preview.read_formatted",
    });
    defer formatted.deinit(allocator);
    const diff = try session_domain.unifiedDiff(allocator, rel, source.bytes, formatted.bytes);
    const policy = classifyPath(rel);
    const syntax = try syntax_guard.checkRewrite(allocator, rel, source.bytes, formatted.bytes);
    const safe = policy.direct_edit_allowed and syntax.allowsWrite();
    // Apply gate: write the formatted bytes back only when the caller asked to
    // apply AND policy permits direct edits to this path (e.g. not vendored or
    // generated) AND the formatted text still parses as well as its input.
    // Any condition false leaves the live file untouched. So does an apply
    // whose output the file already holds: rewriting it would only bump its
    // timestamps and wake every watcher.
    const applied = apply and safe;
    if (applied and !try fileHolds(allocator, context.workspace_store, rel, if (content == null) source.bytes else null, formatted.bytes)) {
        _ = try context.workspace_store.write(.{
            .path = rel,
            .bytes = formatted.bytes,
            .provenance = "editing.format.apply.write_source",
            .intent = .source_mutation,
        });
    }

    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    try obj.put(allocator, "ok", .{ .bool = true });
    try obj.put(allocator, "applied", .{ .bool = applied });
    try obj.put(allocator, "safe_to_apply", .{ .bool = safe });
    try obj.put(allocator, "file", try ownedString(allocator, rel));
    try obj.put(allocator, "policy", try policyValue(allocator, policy));
    try obj.put(allocator, "syntax_check", try syntaxCheckValue(allocator, syntax));
    try obj.put(allocator, "input_source", .{ .string = if (content == null) "workspace_file" else "content" });
    try obj.put(allocator, "source_hash", try hashHexValue(allocator, source.bytes));
    try obj.put(allocator, "updated_hash", try hashHexValue(allocator, formatted.bytes));
    try obj.put(allocator, "changed", .{ .bool = !std.mem.eql(u8, source.bytes, formatted.bytes) });
    try obj.put(allocator, "would_write", .{ .bool = !applied and !std.mem.eql(u8, source.bytes, formatted.bytes) });
    try obj.put(allocator, "diff", .{ .string = diff });
    try obj.put(allocator, "formatted", try ownedString(allocator, formatted.bytes));
    try obj.put(allocator, "preview_retained", .{ .bool = false });
    obj_owned = false;
    return .{ .object = obj };
}

/// Reports whether the source file `rel` already holds exactly `bytes`.
/// `known` is its content when the caller has just read it; otherwise the
/// file is read. A file that is missing or too large to compare does not.
fn fileHolds(allocator: std.mem.Allocator, store: ports.WorkspaceStore, rel: []const u8, known: ?[]const u8, bytes: []const u8) !bool {
    if (known) |current| return std.mem.eql(u8, current, bytes);
    const current = store.read(allocator, .{
        .path = rel,
        .max_bytes = max_session_file_bytes,
        .provenance = "editing.format.apply.read_current",
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotFound, error.StreamTooLong => return false,
        else => return err,
    };
    defer current.deinit(allocator);
    return std.mem.eql(u8, current.bytes, bytes);
}

/// Serializes format check fields into an allocator-owned JSON value; allocation failures propagate.
pub fn formatCheckValue(allocator: std.mem.Allocator, context: app_context.CoreCommandContext, path: []const u8, timeout_ms: i64) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const resolved = try context.workspace_store.resolve(allocator, .{ .path = path, .provenance = "editing.format_check" });
    defer resolved.deinit(allocator);
    const argv = [_][]const u8{ context.tool_paths.zig, "fmt", "--check", resolved.path };
    const result = try context.command_runner.run(allocator, .{
        .argv = &argv,
        .cwd = context.workspace.root,
        .timeout_ms = @intCast(@max(1, timeout_ms)),
        .max_stdout_bytes = core_commands.command_output_limit,
        .max_stderr_bytes = core_commands.command_output_limit,
        .provenance = "editing.format_check",
    });
    defer result.deinit(allocator);
    return commandResultValue(allocator, "zig fmt --check", &argv, context.workspace.root, timeout_ms, result);
}

/// Diffs `content` against the resolved source file and returns the preview as
/// an allocator-owned JSON value. Replaces the whole file with `content` only
/// when `apply` is set and edit policy allows the path; otherwise it is
/// preview-only and the source is left untouched.
pub fn patchPreviewValue(allocator: std.mem.Allocator, context: app_context.CoreCommandContext, file: []const u8, content: []const u8, apply: bool) !std.json.Value {
    const resolved = try context.workspace_store.resolve(allocator, .{ .path = file, .provenance = "editing.patch_preview.resolve" });
    defer resolved.deinit(allocator);
    const rel = try workspaceRelative(allocator, context.workspace.root, resolved.path);
    defer allocator.free(rel);
    const source = try context.workspace_store.read(allocator, .{
        .path = rel,
        .max_bytes = max_session_file_bytes,
        .provenance = "editing.patch_preview.read_source",
    });
    defer source.deinit(allocator);
    const diff = try session_domain.unifiedDiff(allocator, rel, source.bytes, content);
    const policy = classifyPath(rel);
    // Apply gate: both the caller's apply flag and edit policy must agree before
    // the live file is overwritten with arbitrary caller content.
    // Content the file already holds is not written again.
    const applied = apply and policy.direct_edit_allowed;
    if (applied and !std.mem.eql(u8, source.bytes, content)) _ = try context.workspace_store.write(.{
        .path = rel,
        .bytes = content,
        .provenance = "editing.patch_preview.write",
        .intent = .source_mutation,
    });

    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_patch_preview" });
    try obj.put(allocator, "applied", .{ .bool = applied });
    try obj.put(allocator, "safe_to_apply", .{ .bool = policy.direct_edit_allowed });
    try obj.put(allocator, "preview_only", .{ .bool = !applied });
    try obj.put(allocator, "requires_apply", .{ .bool = !apply });
    try obj.put(allocator, "file", try ownedString(allocator, rel));
    try obj.put(allocator, "policy", try policyValue(allocator, policy));
    // Advisory: the content is the caller's own, so parse errors are reported, not refused.
    try obj.put(allocator, "syntax_check", try syntaxCheckValue(allocator, try syntax_guard.checkRewrite(allocator, rel, source.bytes, content)));
    try obj.put(allocator, "source_hash", try hashHexValue(allocator, source.bytes));
    try obj.put(allocator, "updated_hash", try hashHexValue(allocator, content));
    try obj.put(allocator, "changed", .{ .bool = !std.mem.eql(u8, source.bytes, content) });
    try obj.put(allocator, "would_write", .{ .bool = !applied and !std.mem.eql(u8, source.bytes, content) });
    try obj.put(allocator, "diff", .{ .string = diff });
    obj_owned = false;
    return .{ .object = obj };
}

/// One file rewrite a refactor tool has computed. `before` is the content the
/// rewrite was derived from; an apply writes only while the file still holds
/// exactly that.
const PlannedEdit = struct {
    /// Canonical workspace-relative path.
    file: []const u8,
    before: []const u8,
    existed: bool,
    content: []const u8,
    /// The edit only adds text (the receiving side of a move). Additive edits
    /// are written first, so an interrupted move leaves the declaration in
    /// both files rather than in neither.
    additive: bool = false,

    /// Whether applying the edit changes the file.
    fn changes(self: PlannedEdit) bool {
        return !self.existed or !std.mem.eql(u8, self.before, self.content);
    }
};

/// Returns the index of the planned edit for canonical path `file`, if any.
fn plannedEditIndex(edits: []const PlannedEdit, file: []const u8) ?usize {
    for (edits, 0..) |planned, index| {
        if (std.mem.eql(u8, planned.file, file)) return index;
    }
    return null;
}

/// Builds the preview/apply result for a set of computed file rewrites as an
/// allocator-owned JSON value. Each file is classified by its canonical path
/// and its rewritten text is parsed: a Zig or ZON result with parse errors
/// its input did not have is never written (`syntax_check`). Writes happen
/// only when `apply` is set, every file is policy-safe and passes that check,
/// and every file still holds the bytes its rewrite was computed from, so one
/// blocked or stale file suppresses the whole apply. If a write fails, the
/// files already written are restored before the error is returned.
fn replacementSessionValue(allocator: std.mem.Allocator, context: app_context.EditingContext, tool_name: []const u8, edits: []const PlannedEdit, apply: bool, goal: []const u8, limitation: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var files = std.json.Array.init(allocator);
    var blocked_reason: ?[]const u8 = null;
    for (edits) |planned| {
        const policy = classifyPath(planned.file);
        const syntax = try syntax_guard.checkRewrite(allocator, planned.file, planned.before, planned.content);
        if (!policy.direct_edit_allowed) {
            blocked_reason = "edit_policy_blocked";
        } else if (!syntax.allowsWrite() and blocked_reason == null) {
            blocked_reason = "syntax_check_failed";
        }
        const diff = try session_domain.unifiedDiff(allocator, planned.file, planned.before, planned.content);
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "file", try ownedString(allocator, planned.file));
        try item.put(allocator, "changed", .{ .bool = planned.changes() });
        try item.put(allocator, "preimage_identity", try identityValue(allocator, planned.existed, planned.before));
        try item.put(allocator, "updated_identity", try identityValue(allocator, true, planned.content));
        try item.put(allocator, "policy", try policyValue(allocator, policy));
        try item.put(allocator, "syntax_check", try syntaxCheckValue(allocator, syntax));
        try item.put(allocator, "diff", .{ .string = diff });
        try files.append(.{ .object = item });
    }
    var applied = false;
    if (apply and blocked_reason == null) {
        if (try editsAreCurrent(allocator, context, edits)) {
            try writeEdits(context, tool_name, edits);
            applied = true;
        } else {
            blocked_reason = "file_changed_during_edit";
        }
    }
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    try obj.put(allocator, "kind", try ownedString(allocator, tool_name));
    try obj.put(allocator, "schema_version", .{ .integer = schema_version });
    try obj.put(allocator, "applied", .{ .bool = applied });
    try obj.put(allocator, "requires_apply", .{ .bool = !apply });
    try obj.put(allocator, "safe_to_apply", .{ .bool = blocked_reason == null });
    if (blocked_reason) |reason| {
        try obj.put(allocator, "blocked_reason", .{ .string = reason });
        try obj.put(allocator, "resolution", .{ .string = blockedResolution(reason) });
    }
    try obj.put(allocator, "goal", try ownedString(allocator, goal));
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "limitations", try ownedString(allocator, limitation));
    try obj.put(allocator, "next_action", try nextToolValue(allocator, "zigars_patch_session_validate", "validate the refactor before treating it as complete"));
    obj_owned = false;
    return .{ .object = obj };
}

/// What a caller can do about a refactor that was not applied.
fn blockedResolution(reason: []const u8) []const u8 {
    if (std.mem.eql(u8, reason, "edit_policy_blocked")) return "A target is generated, cached, vendored, or version-control metadata; see each file's policy.route. No file was changed.";
    if (std.mem.eql(u8, reason, "syntax_check_failed")) return "The rewritten text would not parse (see each file's syntax_check), so no file was changed. Make this edit by hand or with zigars_patch_session_apply.";
    return "A file changed while the edit was being prepared; no file was changed. Run the tool again.";
}

/// Re-reads every file an apply is about to change and reports whether each
/// still holds exactly the bytes its rewrite was computed from.
fn editsAreCurrent(allocator: std.mem.Allocator, context: app_context.EditingContext, edits: []const PlannedEdit) !bool {
    for (edits) |planned| {
        if (!planned.changes()) continue;
        const fresh = try readSnapshot(allocator, context, planned.file);
        defer fresh.deinit(allocator);
        if (fresh.exists != planned.existed or !std.mem.eql(u8, fresh.bytes, planned.before)) return false;
    }
    return true;
}

/// Writes the changed files, additive edits first. When a write fails, the
/// files already written are restored and the write's error is returned;
/// `EditPartiallyApplied` means that restore failed too. A cancelled call
/// stops before the first write; after it the writes are a critical section
/// that runs, or rolls back, to the end through the committed store calls.
fn writeEdits(context: app_context.EditingContext, tool_name: []const u8, edits: []const PlannedEdit) !void {
    try context.workspace_store.checkCancelled();
    for ([_]bool{ true, false }) |additive_pass| {
        for (edits, 0..) |planned, index| {
            if (planned.additive != additive_pass or !planned.changes()) continue;
            _ = context.workspace_store.writeCommitted(.{
                .path = planned.file,
                .bytes = planned.content,
                .provenance = tool_name,
                .intent = .source_mutation,
            }) catch |err| {
                if (!restoreWrittenEdits(context, edits, additive_pass, index)) return error.EditPartiallyApplied;
                return err;
            };
        }
    }
}

/// Puts back every file `writeEdits` wrote before the write of `failed_index`
/// in the `failed_additive_pass` pass failed. Returns false when one could
/// not be restored.
fn restoreWrittenEdits(context: app_context.EditingContext, edits: []const PlannedEdit, failed_additive_pass: bool, failed_index: usize) bool {
    var restored = true;
    for (edits, 0..) |planned, index| {
        if (!planned.changes()) continue;
        const written = if (planned.additive == failed_additive_pass) index < failed_index else planned.additive;
        if (!written) continue;
        if (planned.existed) {
            _ = context.workspace_store.writeCommitted(.{
                .path = planned.file,
                .bytes = planned.before,
                .provenance = "editing_workflow_rollback",
                .intent = .source_mutation,
            }) catch {
                restored = false;
            };
        } else {
            _ = context.workspace_store.deleteCommitted(.{
                .path = planned.file,
                .missing_ok = true,
                .provenance = "editing_workflow_rollback",
            }) catch {
                restored = false;
            };
        }
    }
    return restored;
}

/// Carries file snapshot data across use case and port boundaries.
const FileSnapshot = struct {
    file: []const u8,
    bytes: []const u8,
    exists: bool,
    read_result: ?ports.WorkspaceReadResult = null,
    /// Set when the snapshot owns `file` (a canonical path it resolved itself).
    owned_file: ?[]const u8 = null,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    fn deinit(self: FileSnapshot, allocator: std.mem.Allocator) void {
        if (self.read_result) |result| result.deinit(allocator);
        if (self.owned_file) |file| allocator.free(file);
    }

    /// Plans replacing this snapshot's content with `content`. The edit
    /// borrows the snapshot's path and bytes.
    fn edit(self: FileSnapshot, content: []const u8) PlannedEdit {
        return .{ .file = self.file, .before = self.bytes, .existed = self.exists, .content = content };
    }
};

/// Reads snapshot data from the provided context without taking ownership of inputs.
/// `path` is used as given; pass a canonical path.
fn readSnapshot(allocator: std.mem.Allocator, context: app_context.EditingContext, path: []const u8) !FileSnapshot {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const result = context.workspace_store.read(allocator, .{
        .path = path,
        .max_bytes = max_session_file_bytes,
        .provenance = "editing_workflow_snapshot",
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotFound => return .{ .file = path, .bytes = "", .exists = false },
        else => return err,
    };
    return .{ .file = path, .bytes = result.bytes, .exists = true, .read_result = result };
}

/// Reads the file at canonical path `path`, which a refactor is about to
/// rewrite and which therefore must exist: a missing file is `FileNotFound`,
/// never an empty source that an apply would then create.
fn readExistingAt(allocator: std.mem.Allocator, context: app_context.EditingContext, path: []const u8) !FileSnapshot {
    const snap = try readSnapshot(allocator, context, path);
    if (!snap.exists) return error.FileNotFound;
    return snap;
}

/// Resolves a caller path to its canonical workspace-relative form and reads
/// that file, which must exist (`FileNotFound`). The snapshot owns the path.
fn readExistingSource(allocator: std.mem.Allocator, context: app_context.EditingContext, path: []const u8) !FileSnapshot {
    const canonical = try patch_sessions.canonicalPath(allocator, context, path, "editing_workflow_resolve");
    errdefer allocator.free(canonical);
    var snap = try readExistingAt(allocator, context, canonical);
    snap.owned_file = canonical;
    return snap;
}

/// Serializes a rewrite's parse verdict into an allocator-owned JSON value.
fn syntaxCheckValue(allocator: std.mem.Allocator, check: syntax_guard.Check) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "status", .{ .string = check.status.text() });
    try obj.put(allocator, "errors_before", if (check.errors_before) |count| .{ .integer = @intCast(count) } else .null);
    try obj.put(allocator, "errors_after", if (check.errors_after) |count| .{ .integer = @intCast(count) } else .null);
    return .{ .object = obj };
}

/// Thin wrapper that keeps callers from importing path_policy directly.
fn classifyPath(path: []const u8) path_policy.PathPolicy {
    return path_policy.classify(path);
}

/// Serializes policy fields into an allocator-owned JSON value; allocation failures propagate.
fn policyValue(allocator: std.mem.Allocator, policy: path_policy.PathPolicy) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "classification", try ownedString(allocator, policy.classification));
    try obj.put(allocator, "direct_edit_allowed", .{ .bool = policy.direct_edit_allowed });
    try obj.put(allocator, "reason", try ownedString(allocator, policy.reason));
    try obj.put(allocator, "route", try ownedString(allocator, policy.route));
    try obj.put(allocator, "source_candidates", try stringArrayValue(allocator, policy.sources));
    try obj.put(allocator, "regeneration_commands", try stringArrayValue(allocator, policy.commands));
    try obj.put(allocator, "confidence", try ownedString(allocator, policy.confidence));
    return .{ .object = obj };
}

/// Serializes identity fields into an allocator-owned JSON value; allocation failures propagate.
fn identityValue(allocator: std.mem.Allocator, exists: bool, bytes: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var identity = try session_domain.identityFromBytes(allocator, exists, bytes);
    defer identity.deinit(allocator);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "exists", .{ .bool = identity.exists });
    try obj.put(allocator, "bytes", .{ .integer = @intCast(identity.bytes) });
    try obj.put(allocator, "sha256", if (identity.sha256) |hash| try ownedString(allocator, hash) else .null);
    return .{ .object = obj };
}

/// Rewrites every `@import("old_import")` occurrence to `@import("new_import")`
/// without touching import names that merely contain the needle as a substring.
fn replaceImportText(allocator: std.mem.Allocator, source: []const u8, old_import: []const u8, new_import: []const u8) ![]const u8 {
    const needle = try std.fmt.allocPrint(allocator, "@import(\"{s}\")", .{old_import});
    defer allocator.free(needle);
    const replacement = try std.fmt.allocPrint(allocator, "@import(\"{s}\")", .{new_import});
    defer allocator.free(replacement);
    return replaceAll(allocator, source, needle, replacement);
}

/// Returns an allocator-owned copy of `source` with every non-overlapping
/// occurrence of `needle` replaced by `replacement`.
fn replaceAll(allocator: std.mem.Allocator, source: []const u8, needle: []const u8, replacement: []const u8) ![]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out = std.ArrayList(u8).empty;
    var index: usize = 0;
    while (std.mem.indexOf(u8, source[index..], needle)) |match_rel| {
        const match_abs = index + match_rel;
        try out.appendSlice(allocator, source[index..match_abs]);
        try out.appendSlice(allocator, replacement);
        index = match_abs + needle.len;
    }
    try out.appendSlice(allocator, source[index..]);
    return out.toOwnedSlice(allocator);
}

/// Returns the byte range covering lines `start_line` through `end_line`
/// (1-based, inclusive). Returns null if either line number is out of range.
fn lineRange(source: []const u8, start_line: usize, end_line: usize) ?ByteRange {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var line: usize = 1;
    var offset: usize = 0;
    var start: ?usize = null;
    var end: ?usize = null;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |text| {
        const line_end = offset + text.len + if (offset + text.len < source.len) @as(usize, 1) else 0;
        if (line == start_line) start = offset;
        if (line == end_line) {
            end = line_end;
            break;
        }
        offset = line_end;
        line += 1;
    }
    if (start) |s| if (end) |e| return .{ .start = s, .end = e };
    return null;
}

/// Returns a new allocator-owned string that is `target` with `decl_text`
/// appended after a blank-line separator. Ensures the result ends with a newline.
fn appendDeclText(allocator: std.mem.Allocator, target: []const u8, decl_text: []const u8) ![]const u8 {
    // Append in deterministic order so completion and snapshot output remain stable.
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(allocator, target);
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(allocator, '\n');
    if (out.items.len > 0) try out.append(allocator, '\n');
    try out.appendSlice(allocator, decl_text);
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

/// Returns an allocator-owned concatenation of `a`, `b`, and `c`.
/// Used to splice a declaration out of a source file by joining the prefix,
/// an empty middle gap, and the suffix in one allocation.
fn concat3(allocator: std.mem.Allocator, a: []const u8, b: []const u8, c: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(allocator, a);
    try out.appendSlice(allocator, b);
    try out.appendSlice(allocator, c);
    return out.toOwnedSlice(allocator);
}

/// Serializes string array fields into an allocator-owned JSON value; allocation failures propagate.
fn stringArrayValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(try ownedString(allocator, value));
    return .{ .array = array };
}

/// Builds a `{tool, reason}` guidance object telling callers which tool to
/// invoke next after a refactor step completes.
fn nextToolValue(allocator: std.mem.Allocator, tool: []const u8, reason: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "tool", try ownedString(allocator, tool));
    try obj.put(allocator, "reason", try ownedString(allocator, reason));
    return .{ .object = obj };
}

/// Serializes command result fields into an allocator-owned JSON value; allocation failures propagate.
fn commandResultValue(allocator: std.mem.Allocator, title: []const u8, argv: []const []const u8, cwd: []const u8, timeout_ms: i64, result: ports.CommandResult) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    const term = result.effectiveTerm();
    try obj.put(allocator, "kind", .{ .string = "command" });
    try obj.put(allocator, "title", try ownedString(allocator, title));
    try obj.put(allocator, "ok", .{ .bool = !term.failed() and !result.timed_out });
    try obj.put(allocator, "cwd", try ownedString(allocator, cwd));
    try obj.put(allocator, "argv", try stringArrayValue(allocator, argv));
    try obj.put(allocator, "timeout_ms", .{ .integer = timeout_ms });
    try obj.put(allocator, "duration_ms", .{ .integer = @intCast(result.duration_ms) });
    try obj.put(allocator, "exit_code", .{ .integer = result.exit_code });
    try obj.put(allocator, "stdout", try ownedString(allocator, result.stdout));
    try obj.put(allocator, "stderr", try ownedString(allocator, result.stderr));
    try obj.put(allocator, "stdout_truncated", .{ .bool = result.stdout_truncated });
    try obj.put(allocator, "stderr_truncated", .{ .bool = result.stderr_truncated });
    try obj.put(allocator, "output_limit_mode", .{ .string = core_commands.command_output_limit_mode });
    try obj.put(allocator, "output_limit_exceeded", .{ .bool = result.stdout_truncated or result.stderr_truncated });
    obj_owned = false;
    return .{ .object = obj };
}

/// Returns a 16-hex-char Wyhash digest of `bytes` as a JSON string value.
/// Used for change-detection identity in format/patch results; not cryptographic.
fn hashHexValue(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    return .{ .string = try std.fmt.allocPrint(allocator, "{x:0>16}", .{std.hash.Wyhash.hash(0, bytes)}) };
}

/// Dupes `text` into the allocator and wraps it as a JSON string value.
/// The JSON object that holds this value takes ownership of the allocation.
fn ownedString(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    return .{ .string = try allocator.dupe(u8, text) };
}

/// Workspace-relative form of a path the workspace store already resolved;
/// see `patch_sessions.workspaceRelative`. A path that is not under `root` is
/// an error rather than being passed through, so a result or a policy decision
/// is never based on a path the sandbox did not vouch for.
fn workspaceRelative(allocator: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    return patch_sessions.workspaceRelative(allocator, root, path);
}

const fakes = @import("../../../testing/fakes/root.zig");

test "replacement sessions apply safe changed files through workspace store" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = app_context.EditingContext{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .workspace_store = workspace.port(),
        .clock_and_ids = clock.port(),
    };

    // The caller read the file to compute the edit; the apply reads it once
    // more and writes only because it still holds those bytes.
    try workspace.expectRead(.{ .path = "src/main.zig", .max_bytes = max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, "const old = true;\n");
    try workspace.expectWrite(.{ .path = "src/main.zig", .bytes = "const new = true;\n", .provenance = "zig_test_edit", .intent = .source_mutation }, .{ .bytes_written = "const new = true;\n".len });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const edits = [_]PlannedEdit{.{ .file = "src/main.zig", .before = "const old = true;\n", .existed = true, .content = "const new = true;\n" }};
    const value = try replacementSessionValue(arena.allocator(), context, "zig_test_edit", &edits, true, "replace fixture", "unit test limitation");
    try std.testing.expect(value.object.get("applied").?.bool);
    try std.testing.expect(value.object.get("safe_to_apply").?.bool);
    try std.testing.expectEqualStrings("ok", value.object.get("files").?.array.items[0].object.get("syntax_check").?.object.get("status").?.string);
    try workspace.verify();
    try clock.verify();
}

/// Editing context over fake ports rooted at `/workspace`.
fn testEditingContext(workspace: *fakes.FakeWorkspaceStore, clock: *fakes.FakeClockAndIds) app_context.EditingContext {
    return .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .workspace_store = workspace.port(),
        .clock_and_ids = clock.port(),
    };
}

/// Queues the canonicalization of `path` to `/workspace/<canonical>`.
fn expectCanonical(workspace: *fakes.FakeWorkspaceStore, path: []const u8, provenance: []const u8, comptime canonical: []const u8) !void {
    try workspace.expectResolve(.{ .path = path, .for_output = true, .provenance = provenance }, "/workspace/" ++ canonical);
}

/// Queues one snapshot read of canonical path `path`.
fn expectSnapshot(workspace: *fakes.FakeWorkspaceStore, path: []const u8, bytes: []const u8) !void {
    try workspace.expectRead(.{ .path = path, .max_bytes = max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, bytes);
}

test "replacement sessions refuse a rewrite that adds parse errors" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = testEditingContext(&workspace, &clock);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const before = "const a = 1;\nconst b = 2;\n";
    const edits = [_]PlannedEdit{
        .{ .file = "src/ok.zig", .before = before, .existed = true, .content = "const b = 2;\nconst a = 1;\n" },
        .{ .file = "src/broken.zig", .before = before, .existed = true, .content = "const a = 1;\n});\nconst b = 2;\n" },
    };
    // apply=true, yet nothing is read again and nothing is written: one
    // broken result holds back the whole edit.
    const value = try replacementSessionValue(arena.allocator(), context, "zig_test_edit", &edits, true, "replace fixture", "unit test limitation");
    try std.testing.expect(!value.object.get("applied").?.bool);
    try std.testing.expect(!value.object.get("safe_to_apply").?.bool);
    try std.testing.expectEqualStrings("syntax_check_failed", value.object.get("blocked_reason").?.string);
    const files = value.object.get("files").?.array.items;
    try std.testing.expectEqualStrings("ok", files[0].object.get("syntax_check").?.object.get("status").?.string);
    const broken = files[1].object.get("syntax_check").?.object;
    try std.testing.expectEqualStrings("new_parse_errors", broken.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 0), broken.get("errors_before").?.integer);
    try std.testing.expect(broken.get("errors_after").?.integer > 0);
    try std.testing.expectEqual(@as(usize, 0), workspace.readCalls().len);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);

    // A file that already failed to parse may be rewritten as long as the
    // rewrite adds no further errors, and a non-Zig file is not parsed.
    try expectSnapshot(&workspace, "src/legacy.zig", "const a = ;\nconst b = 2;\n");
    try expectSnapshot(&workspace, "notes.txt", "(((\n");
    try workspace.expectWrite(.{ .path = "src/legacy.zig", .bytes = "const b = 2;\nconst a = ;\n", .provenance = "zig_test_edit", .intent = .source_mutation }, .{ .bytes_written = 24 });
    try workspace.expectWrite(.{ .path = "notes.txt", .bytes = "((((\n", .provenance = "zig_test_edit", .intent = .source_mutation }, .{ .bytes_written = 5 });
    const tolerated = [_]PlannedEdit{
        .{ .file = "src/legacy.zig", .before = "const a = ;\nconst b = 2;\n", .existed = true, .content = "const b = 2;\nconst a = ;\n" },
        .{ .file = "notes.txt", .before = "(((\n", .existed = true, .content = "((((\n" },
    };
    const applied = try replacementSessionValue(arena.allocator(), context, "zig_test_edit", &tolerated, true, "replace fixture", "unit test limitation");
    try std.testing.expect(applied.object.get("applied").?.bool);
    try std.testing.expectEqualStrings("not_checked", applied.object.get("files").?.array.items[1].object.get("syntax_check").?.object.get("status").?.string);
    try workspace.verify();
    try clock.verify();
}

test "replacement sessions write nothing when a file changed after the edit was computed" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = testEditingContext(&workspace, &clock);

    try expectSnapshot(&workspace, "src/a.zig", "const a = 1;\n");
    try expectSnapshot(&workspace, "src/b.zig", "const raced = true;\n");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const edits = [_]PlannedEdit{
        .{ .file = "src/a.zig", .before = "const a = 1;\n", .existed = true, .content = "const a = 2;\n" },
        .{ .file = "src/b.zig", .before = "const b = 1;\n", .existed = true, .content = "const b = 2;\n" },
    };
    const value = try replacementSessionValue(arena.allocator(), context, "zig_test_edit", &edits, true, "replace fixture", "unit test limitation");
    try std.testing.expect(!value.object.get("applied").?.bool);
    try std.testing.expectEqualStrings("file_changed_during_edit", value.object.get("blocked_reason").?.string);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "replacement sessions restore written files when a later write fails" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = testEditingContext(&workspace, &clock);

    try expectSnapshot(&workspace, "src/from.zig", "const keep = 1;\nconst moved = 2;\n");
    try workspace.expectReadError(.{ .path = "src/to.zig", .max_bytes = max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, error.FileNotFound);
    // The additive target is written first; when the source write then
    // fails, the freshly created target is removed again.
    try workspace.expectWrite(.{ .path = "src/to.zig", .bytes = "const moved = 2;\n", .provenance = "zig_test_edit", .intent = .source_mutation }, .{ .bytes_written = 17 });
    try workspace.expectWriteError(.{ .path = "src/from.zig", .bytes = "const keep = 1;\n", .provenance = "zig_test_edit", .intent = .source_mutation }, error.AccessDenied);
    try workspace.expectDelete(.{ .path = "src/to.zig", .missing_ok = true, .provenance = "editing_workflow_rollback" }, .{ .deleted = true });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const edits = [_]PlannedEdit{
        .{ .file = "src/from.zig", .before = "const keep = 1;\nconst moved = 2;\n", .existed = true, .content = "const keep = 1;\n" },
        .{ .file = "src/to.zig", .before = "", .existed = false, .content = "const moved = 2;\n", .additive = true },
    };
    try std.testing.expectError(error.AccessDenied, replacementSessionValue(arena.allocator(), context, "zig_test_edit", &edits, true, "replace fixture", "unit test limitation"));
    try std.testing.expectEqual(@as(usize, 1), workspace.deleteCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "moveDeclValue moves a declaration with its own doc comment and leaves the neighbour's behind" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = testEditingContext(&workspace, &clock);

    const source =
        \\const std = @import("std");
        \\
        \\/// Adds two numbers.
        \\pub fn add(a: u32, b: u32) u32 {
        \\    return a + b;
        \\}
        \\
        \\/// Subtracts two numbers.
        \\pub fn sub(a: u32, b: u32) u32 {
        \\    return a - b;
        \\}
        \\
    ;
    const target = "const t = 1;\n";
    const source_after =
        \\const std = @import("std");
        \\
        \\/// Subtracts two numbers.
        \\pub fn sub(a: u32, b: u32) u32 {
        \\    return a - b;
        \\}
        \\
    ;
    const target_after =
        \\const t = 1;
        \\
        \\/// Adds two numbers.
        \\pub fn add(a: u32, b: u32) u32 {
        \\    return a + b;
        \\}
        \\
    ;
    try expectCanonical(&workspace, "src/m.zig", "editing_workflow_resolve", "src/m.zig");
    try expectCanonical(&workspace, "./src/t.zig", "editing_workflow_resolve", "src/t.zig");
    // Planning reads, then the apply's re-reads. The target is written first.
    try expectSnapshot(&workspace, "src/m.zig", source);
    try expectSnapshot(&workspace, "src/t.zig", target);
    try expectSnapshot(&workspace, "src/m.zig", source);
    try expectSnapshot(&workspace, "src/t.zig", target);
    try workspace.expectWrite(.{ .path = "src/t.zig", .bytes = target_after, .provenance = "zig_move_decl", .intent = .source_mutation }, .{ .bytes_written = target_after.len });
    try workspace.expectWrite(.{ .path = "src/m.zig", .bytes = source_after, .provenance = "zig_move_decl", .intent = .source_mutation }, .{ .bytes_written = source_after.len });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try moveDeclValue(arena.allocator(), context, "src/m.zig", "./src/t.zig", "add", true);
    try std.testing.expect(value.object.get("applied").?.bool);
    const files = value.object.get("files").?.array.items;
    try std.testing.expectEqualStrings("src/m.zig", files[0].object.get("file").?.string);
    try std.testing.expectEqualStrings("src/t.zig", files[1].object.get("file").?.string);
    try workspace.verify();
    try clock.verify();
}

test "moveDeclValue reports a missing declaration or source file without creating anything" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = testEditingContext(&workspace, &clock);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try expectCanonical(&workspace, "src/m.zig", "editing_workflow_resolve", "src/m.zig");
    try expectCanonical(&workspace, "src/t.zig", "editing_workflow_resolve", "src/t.zig");
    try expectSnapshot(&workspace, "src/m.zig", "const present = 1;\n");
    try workspace.expectReadError(.{ .path = "src/t.zig", .max_bytes = max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, error.FileNotFound);
    try std.testing.expectError(error.DeclarationNotFound, moveDeclValue(arena.allocator(), context, "src/m.zig", "src/t.zig", "absent", true));

    try expectCanonical(&workspace, "src/gone.zig", "editing_workflow_resolve", "src/gone.zig");
    try expectCanonical(&workspace, "src/t.zig", "editing_workflow_resolve", "src/t.zig");
    try workspace.expectReadError(.{ .path = "src/gone.zig", .max_bytes = max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, error.FileNotFound);
    try std.testing.expectError(error.FileNotFound, moveDeclValue(arena.allocator(), context, "src/gone.zig", "src/t.zig", "present", true));

    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "organizeImportsValue keeps doc comments with their imports and multi-line imports in place" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = testEditingContext(&workspace, &clock);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const documented =
        \\const std = @import("std");
        \\
        \\/// The b module.
        \\pub const b = @import("b.zig");
        \\/// The a module.
        \\pub const a = @import("a.zig");
        \\
    ;
    const documented_after =
        \\const std = @import("std");
        \\/// The a module.
        \\pub const a = @import("a.zig");
        \\/// The b module.
        \\pub const b = @import("b.zig");
        \\
    ;
    try expectCanonical(&workspace, "src/root.zig", "editing_workflow_resolve", "src/root.zig");
    try expectSnapshot(&workspace, "src/root.zig", documented);
    try expectSnapshot(&workspace, "src/root.zig", documented);
    try workspace.expectWrite(.{ .path = "src/root.zig", .bytes = documented_after, .provenance = "zig_organize_imports", .intent = .source_mutation }, .{ .bytes_written = documented_after.len });
    const organized = try organizeImportsValue(arena.allocator(), context, "src/root.zig", true);
    try std.testing.expect(organized.object.get("applied").?.bool);

    // The import fed through a multi-line call is one statement over three
    // lines. It is not an import declaration this tool moves: it stays whole
    // while the two plain imports around it are gathered and sorted.
    const multi_line =
        \\const std = @import("std");
        \\const cfg = @import("cfg.zig").make(.{
        \\    .x = 1,
        \\});
        \\const a = @import("a.zig");
        \\
    ;
    const multi_line_after =
        \\const a = @import("a.zig");
        \\const std = @import("std");
        \\const cfg = @import("cfg.zig").make(.{
        \\    .x = 1,
        \\});
        \\
    ;
    try expectCanonical(&workspace, "src/multi.zig", "editing_workflow_resolve", "src/multi.zig");
    try expectSnapshot(&workspace, "src/multi.zig", multi_line);
    const preview = try organizeImportsValue(arena.allocator(), context, "src/multi.zig", false);
    const file = preview.object.get("files").?.array.items[0].object;
    try std.testing.expectEqualStrings("ok", file.get("syntax_check").?.object.get("status").?.string);
    var expected_identity = try session_domain.identityFromBytes(arena.allocator(), true, multi_line_after);
    defer expected_identity.deinit(arena.allocator());
    try std.testing.expectEqualStrings(expected_identity.sha256.?, file.get("updated_identity").?.object.get("sha256").?.string);
    try workspace.verify();
    try clock.verify();
}

test "organizeImportsValue and updateImportsValue report a missing file instead of creating it" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = testEditingContext(&workspace, &clock);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try expectCanonical(&workspace, "src/typo_nope.zig", "editing_workflow_resolve", "src/typo_nope.zig");
    try workspace.expectReadError(.{ .path = "src/typo_nope.zig", .max_bytes = max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, error.FileNotFound);
    try std.testing.expectError(error.FileNotFound, organizeImportsValue(arena.allocator(), context, "src/typo_nope.zig", true));

    try expectCanonical(&workspace, "src/typo_nope.zig", "editing_workflow_resolve", "src/typo_nope.zig");
    try workspace.expectReadError(.{ .path = "src/typo_nope.zig", .max_bytes = max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, error.FileNotFound);
    try std.testing.expectError(error.FileNotFound, updateImportsValue(arena.allocator(), context, &.{"src/typo_nope.zig"}, "a.zig", "b.zig", true));

    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "refactor tools classify the canonical path, not the caller's spelling" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = testEditingContext(&workspace, &clock);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // `src/link.zig` is a symlink into vendor/, `./src/a.zig` and `src/a.zig`
    // are one file: the vendored file is blocked and the source file is
    // edited once.
    try expectCanonical(&workspace, "src/link.zig", "editing_workflow_resolve", "vendor/dep.zig");
    try expectSnapshot(&workspace, "vendor/dep.zig", "const x = @import(\"old.zig\");\n");
    try expectCanonical(&workspace, "./src/a.zig", "editing_workflow_resolve", "src/a.zig");
    try expectSnapshot(&workspace, "src/a.zig", "const y = @import(\"old.zig\");\n");
    try expectCanonical(&workspace, "src/a.zig", "editing_workflow_resolve", "src/a.zig");
    try expectSnapshot(&workspace, "src/a.zig", "const y = @import(\"old.zig\");\n");
    const value = try updateImportsValue(arena.allocator(), context, &.{ "src/link.zig", "./src/a.zig", "src/a.zig" }, "old.zig", "new.zig", true);
    try std.testing.expect(!value.object.get("applied").?.bool);
    try std.testing.expectEqualStrings("edit_policy_blocked", value.object.get("blocked_reason").?.string);
    const files = value.object.get("files").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings("vendor/dep.zig", files[0].object.get("file").?.string);
    try std.testing.expectEqualStrings("vendor", files[0].object.get("policy").?.object.get("classification").?.string);
    try std.testing.expectEqualStrings("src/a.zig", files[1].object.get("file").?.string);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "editPolicyCheckValue classifies what each path resolves to" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = testEditingContext(&workspace, &clock);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const provenance = "editing.edit_policy_check";
    try expectCanonical(&workspace, "src/main.zig", provenance, "src/main.zig");
    try expectCanonical(&workspace, "src/../vendor/dep.zig", provenance, "vendor/dep.zig");
    try expectCanonical(&workspace, "src/link.zig", provenance, "vendor/dep.zig");
    try expectCanonical(&workspace, "docs/../.git/config", provenance, ".git/config");
    try workspace.expectResolveError(.{ .path = "../outside.zig", .for_output = true, .provenance = provenance }, error.PathOutsideWorkspace);

    const value = try editPolicyCheckValue(arena.allocator(), context, &.{ "src/main.zig", "src/../vendor/dep.zig", "src/link.zig", "docs/../.git/config", "../outside.zig" });
    try std.testing.expect(!value.object.get("allow_direct_edit").?.bool);
    const checked = value.object.get("checked").?.array.items;
    const expected = [_]struct { canonical: ?[]const u8, classification: []const u8 }{
        .{ .canonical = "src/main.zig", .classification = "source" },
        .{ .canonical = "vendor/dep.zig", .classification = "vendor" },
        .{ .canonical = "vendor/dep.zig", .classification = "vendor" },
        .{ .canonical = ".git/config", .classification = "vcs_metadata" },
        .{ .canonical = null, .classification = "outside_workspace" },
    };
    for (expected, checked) |want, got| {
        if (want.canonical) |canonical| {
            try std.testing.expectEqualStrings(canonical, got.object.get("canonical_path").?.string);
        } else {
            try std.testing.expect(got.object.get("canonical_path").? == .null);
        }
        try std.testing.expectEqualStrings(want.classification, got.object.get("policy").?.object.get("classification").?.string);
    }
    // Blocked paths are reported in the caller's own spelling.
    const blocked = value.object.get("blocked_paths").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), blocked.len);
    try std.testing.expectEqualStrings("src/../vendor/dep.zig", blocked[0].string);
    try workspace.verify();
    try clock.verify();
}

test "formatValue formats supplied content without reading source on preview" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    const context = app_context.CoreCommandContext{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zig = "zig" },
        .timeouts = .{ .command_ms = 1000 },
        .zls_state = .{},
        .command_runner = runner.port(),
        .workspace_store = workspace.port(),
    };

    const rel = "src/main.zig";
    const input = "const x=1;\n";
    const formatted_text = "const x = 1;\n";
    const preview_name = try std.fmt.allocPrint(std.testing.allocator, "{x:0>16}.zig", .{std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, rel), input)});
    defer std.testing.allocator.free(preview_name);
    const preview_path = try std.fs.path.join(std.testing.allocator, &.{ ".zigars-cache", "format-preview", preview_name });
    defer std.testing.allocator.free(preview_path);
    const preview_abs = try std.fs.path.join(std.testing.allocator, &.{ "/workspace", preview_path });
    defer std.testing.allocator.free(preview_abs);

    try workspace.expectResolve(.{ .path = rel, .provenance = "editing.format" }, "/workspace/src/main.zig");
    try workspace.expectWrite(.{ .path = preview_path, .bytes = input, .provenance = "editing.format.preview.write_preview" }, .{ .bytes_written = input.len });
    try workspace.expectResolve(.{ .path = preview_path, .for_output = true, .provenance = "editing.format.preview.resolve_preview" }, preview_abs);
    try runner.expectRun(.{
        .argv = &.{ "zig", "fmt", preview_abs },
        .cwd = "/workspace",
        .timeout_ms = 1000,
        .max_stdout_bytes = core_commands.command_output_limit,
        .max_stderr_bytes = core_commands.command_output_limit,
        .provenance = "editing.format.preview.run",
    }, .{ .exit_code = 0 });
    try workspace.expectRead(.{ .path = preview_path, .max_bytes = max_session_file_bytes, .for_output = true, .provenance = "editing.format.preview.read_formatted" }, formatted_text);
    try workspace.expectDelete(.{ .path = preview_path, .missing_ok = true, .provenance = "editing.format.preview.cleanup" }, .{ .deleted = true });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try formatValue(arena.allocator(), context, rel, input, false, 1000);
    try std.testing.expect(value.object.get("ok").?.bool);
    try std.testing.expect(!value.object.get("applied").?.bool);
    try std.testing.expectEqualStrings("content", value.object.get("input_source").?.string);
    try std.testing.expect(value.object.get("changed").?.bool);
    try std.testing.expectEqualStrings(formatted_text, value.object.get("formatted").?.string);
    try std.testing.expectEqual(@as(usize, 1), workspace.readCalls().len);
    try std.testing.expectEqualStrings(preview_path, workspace.readCalls()[0].path);
    try std.testing.expectEqual(@as(usize, 1), workspace.writeCalls().len);
    try workspace.verify();
    try runner.verify();
}

test "readSnapshot treats missing files as empty absent snapshots" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = app_context.EditingContext{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .workspace_store = workspace.port(),
        .clock_and_ids = clock.port(),
    };

    try workspace.expectReadError(.{ .path = "missing.zig", .max_bytes = max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, error.FileNotFound);
    const snapshot = try readSnapshot(std.testing.allocator, context, "missing.zig");
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expect(!snapshot.exists);
    try std.testing.expectEqualStrings("missing.zig", snapshot.file);
    try std.testing.expectEqualStrings("", snapshot.bytes);
    try workspace.verify();
    try clock.verify();
}

test "editing range helpers return null for absent declarations and out of range lines" {
    try std.testing.expect(try source_edits.declarationSpan(std.testing.allocator, "const present = 1;\n", "missing") == null);
    try std.testing.expect(lineRange("one\n", 3, 4) == null);
}

test "moveDeclValue rejects identical source and target file before touching the workspace" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const context = app_context.EditingContext{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .workspace_store = workspace.port(),
        .clock_and_ids = clock.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // A same-file move would otherwise duplicate the decl and drop its removal; reject up front.
    // The two spellings differ as strings and are one file once resolved.
    try expectCanonical(&workspace, "src/main.zig", "editing_workflow_resolve", "src/main.zig");
    try expectCanonical(&workspace, "./src/main.zig", "editing_workflow_resolve", "src/main.zig");
    try std.testing.expectError(error.SameSourceAndTarget, moveDeclValue(arena.allocator(), context, "src/main.zig", "./src/main.zig", "value", true));
    try expectCanonical(&workspace, "src/main.zig", "editing_workflow_resolve", "src/main.zig");
    try expectCanonical(&workspace, "src/alias.zig", "editing_workflow_resolve", "src/main.zig");
    try std.testing.expectError(error.SameSourceAndTarget, extractDeclValue(arena.allocator(), context, "src/main.zig", "src/alias.zig", 1, 1, true));
    // No snapshot read or source write should have happened.
    try std.testing.expectEqual(@as(usize, 0), workspace.readCalls().len);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try clock.verify();
}

test "formatValue refuses to apply onto a vendored path and flags safe_to_apply false" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    const context = app_context.CoreCommandContext{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zig = "zig" },
        .timeouts = .{ .command_ms = 1000 },
        .zls_state = .{},
        .command_runner = runner.port(),
        .workspace_store = workspace.port(),
    };

    const rel = "vendor/dep.zig";
    const input = "const x=1;\n";
    const formatted_text = "const x = 1;\n";
    const preview_name = try std.fmt.allocPrint(std.testing.allocator, "{x:0>16}.zig", .{std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, rel), input)});
    defer std.testing.allocator.free(preview_name);
    const preview_path = try std.fs.path.join(std.testing.allocator, &.{ ".zigars-cache", "format-preview", preview_name });
    defer std.testing.allocator.free(preview_path);
    const preview_abs = try std.fs.path.join(std.testing.allocator, &.{ "/workspace", preview_path });
    defer std.testing.allocator.free(preview_abs);

    try workspace.expectResolve(.{ .path = rel, .provenance = "editing.format" }, "/workspace/vendor/dep.zig");
    try workspace.expectWrite(.{ .path = preview_path, .bytes = input, .provenance = "editing.format.preview.write_preview" }, .{ .bytes_written = input.len });
    try workspace.expectResolve(.{ .path = preview_path, .for_output = true, .provenance = "editing.format.preview.resolve_preview" }, preview_abs);
    try runner.expectRun(.{
        .argv = &.{ "zig", "fmt", preview_abs },
        .cwd = "/workspace",
        .timeout_ms = 1000,
        .max_stdout_bytes = core_commands.command_output_limit,
        .max_stderr_bytes = core_commands.command_output_limit,
        .provenance = "editing.format.preview.run",
    }, .{ .exit_code = 0 });
    try workspace.expectRead(.{ .path = preview_path, .max_bytes = max_session_file_bytes, .for_output = true, .provenance = "editing.format.preview.read_formatted" }, formatted_text);
    try workspace.expectDelete(.{ .path = preview_path, .missing_ok = true, .provenance = "editing.format.preview.cleanup" }, .{ .deleted = true });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try formatValue(arena.allocator(), context, rel, input, true, 1000);
    try std.testing.expect(value.object.get("ok").?.bool);
    // apply=true must NOT land on a vendored path; only the preview write is expected.
    try std.testing.expect(!value.object.get("applied").?.bool);
    try std.testing.expect(!value.object.get("safe_to_apply").?.bool);
    try std.testing.expectEqualStrings("vendor", value.object.get("policy").?.object.get("classification").?.string);
    try std.testing.expectEqual(@as(usize, 1), workspace.writeCalls().len);
    try std.testing.expectEqualStrings(preview_path, workspace.writeCalls()[0].path);
    try workspace.verify();
    try runner.verify();
}

test "patchPreviewValue refuses to apply onto a vendored path and flags safe_to_apply false" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    const context = app_context.CoreCommandContext{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zig = "zig" },
        .timeouts = .{ .command_ms = 1000 },
        .zls_state = .{},
        .command_runner = runner.port(),
        .workspace_store = workspace.port(),
    };

    const rel = "vendor/dep.zig";
    try workspace.expectResolve(.{ .path = rel, .provenance = "editing.patch_preview.resolve" }, "/workspace/vendor/dep.zig");
    try workspace.expectRead(.{ .path = rel, .max_bytes = max_session_file_bytes, .provenance = "editing.patch_preview.read_source" }, "const old = 1;\n");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try patchPreviewValue(arena.allocator(), context, rel, "const new = 2;\n", true);
    // apply=true must NOT land arbitrary content on a vendored path.
    try std.testing.expect(!value.object.get("applied").?.bool);
    try std.testing.expect(!value.object.get("safe_to_apply").?.bool);
    try std.testing.expect(value.object.get("preview_only").?.bool);
    try std.testing.expectEqualStrings("vendor", value.object.get("policy").?.object.get("classification").?.string);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try runner.verify();
}

/// A fake store behind a cancellation flag, honoured the way the real store
/// honours its cancellation token: once the flag is set, `write`, `delete`,
/// and `checkCancelled` fail with Cancelled and only the committed calls
/// still reach the fake. The flag trips after `trip_after_writes` committed
/// writes, as if the client cancelled while an apply was writing.
const CancellingStore = struct {
    inner: ports.WorkspaceStore,
    cancelled: bool = false,
    trip_after_writes: ?usize = null,

    const vtable = ports.WorkspaceStore.VTable{
        .resolve = resolve,
        .read = read,
        .write = write,
        .delete = delete,
        .write_committed = writeCommitted,
        .delete_committed = deleteCommitted,
        .check_cancelled = checkCancelled,
    };

    fn port(self: *CancellingStore) ports.WorkspaceStore {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn of(ptr: *anyopaque) *CancellingStore {
        return @ptrCast(@alignCast(ptr));
    }

    fn resolve(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceResolveRequest) ports.PortError!ports.WorkspaceResolveResult {
        return of(ptr).inner.resolve(allocator, request);
    }

    fn read(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        return of(ptr).inner.read(allocator, request);
    }

    fn write(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        try checkCancelled(ptr);
        return of(ptr).inner.write(request);
    }

    fn delete(ptr: *anyopaque, request: ports.WorkspaceDeleteRequest) ports.PortError!ports.WorkspaceDeleteResult {
        try checkCancelled(ptr);
        return of(ptr).inner.delete(request);
    }

    fn writeCommitted(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self = of(ptr);
        defer if (self.trip_after_writes) |*left| {
            if (left.* <= 1) self.cancelled = true;
            left.* -|= 1;
        };
        return self.inner.write(request);
    }

    fn deleteCommitted(ptr: *anyopaque, request: ports.WorkspaceDeleteRequest) ports.PortError!ports.WorkspaceDeleteResult {
        return of(ptr).inner.delete(request);
    }

    fn checkCancelled(ptr: *anyopaque) ports.PortError!void {
        if (of(ptr).cancelled) return error.Cancelled;
    }
};

test "refactor applies cancelled after their first write still finish or roll back" {
    // The texts of the moveDeclValue doc-comment test above.
    const source = "const std = @import(\"std\");\n\n/// Adds two numbers.\npub fn add(a: u32, b: u32) u32 {\n    return a + b;\n}\n\n/// Subtracts two numbers.\npub fn sub(a: u32, b: u32) u32 {\n    return a - b;\n}\n";
    const target = "const t = 1;\n";
    const source_after = "const std = @import(\"std\");\n\n/// Subtracts two numbers.\npub fn sub(a: u32, b: u32) u32 {\n    return a - b;\n}\n";
    const target_after = "const t = 1;\n\n/// Adds two numbers.\npub fn add(a: u32, b: u32) u32 {\n    return a + b;\n}\n";
    for ([_]enum { before_writes, rollback, finish }{ .before_writes, .rollback, .finish }) |scenario| {
        var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
        defer workspace.deinit();
        var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
        defer clock.deinit();
        var store: CancellingStore = .{ .inner = workspace.port() };
        const context: app_context.EditingContext = .{
            .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
            .workspace_store = store.port(),
            .clock_and_ids = clock.port(),
        };

        try expectCanonical(&workspace, "src/m.zig", "editing_workflow_resolve", "src/m.zig");
        try expectCanonical(&workspace, "src/t.zig", "editing_workflow_resolve", "src/t.zig");
        for (0..2) |_| {
            try expectSnapshot(&workspace, "src/m.zig", source);
            try expectSnapshot(&workspace, "src/t.zig", target);
        }
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        switch (scenario) {
            // Cancelled before the apply starts: it stops before any write.
            .before_writes => {
                store.cancelled = true;
                try std.testing.expectError(error.Cancelled, moveDeclValue(arena.allocator(), context, "src/m.zig", "src/t.zig", "add", true));
                try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
            },
            // Cancelled after the target write, and the source write fails:
            // the target is still put back.
            .rollback => {
                store.trip_after_writes = 1;
                try workspace.expectWrite(.{ .path = "src/t.zig", .bytes = target_after, .provenance = "zig_move_decl", .intent = .source_mutation }, .{ .bytes_written = target_after.len });
                try workspace.expectWriteError(.{ .path = "src/m.zig", .bytes = source_after, .provenance = "zig_move_decl", .intent = .source_mutation }, error.AccessDenied);
                try workspace.expectWrite(.{ .path = "src/t.zig", .bytes = target, .provenance = "editing_workflow_rollback", .intent = .source_mutation }, .{ .bytes_written = target.len });
                try std.testing.expectError(error.AccessDenied, moveDeclValue(arena.allocator(), context, "src/m.zig", "src/t.zig", "add", true));
                try std.testing.expect(store.cancelled);
            },
            // Cancelled after the target write with nothing failing: the move
            // completes instead of leaving the declaration in both files.
            .finish => {
                store.trip_after_writes = 1;
                try workspace.expectWrite(.{ .path = "src/t.zig", .bytes = target_after, .provenance = "zig_move_decl", .intent = .source_mutation }, .{ .bytes_written = target_after.len });
                try workspace.expectWrite(.{ .path = "src/m.zig", .bytes = source_after, .provenance = "zig_move_decl", .intent = .source_mutation }, .{ .bytes_written = source_after.len });
                const value = try moveDeclValue(arena.allocator(), context, "src/m.zig", "src/t.zig", "add", true);
                try std.testing.expect(value.object.get("applied").?.bool);
                try std.testing.expect(store.cancelled);
            },
        }
        try workspace.verify();
        try clock.verify();
    }
}

/// Queues what a format of `rel` holding `input` takes up to the read of
/// the formatted preview, which returns `formatted_text`.
fn expectFormatPreview(workspace: *fakes.FakeWorkspaceStore, runner: *fakes.FakeCommandRunner, rel: []const u8, input: []const u8, formatted_text: []const u8, from_file: bool) !void {
    const allocator = std.testing.allocator;
    const preview_name = try std.fmt.allocPrint(allocator, "{x:0>16}.zig", .{std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, rel), input)});
    defer allocator.free(preview_name);
    const preview_path = try std.fs.path.join(allocator, &.{ ".zigars-cache", "format-preview", preview_name });
    defer allocator.free(preview_path);
    // The fake root is POSIX-style on every host, so the absolute paths the
    // fake resolves to are joined with `/` (std.fs.path.join would use `\`
    // on Windows, which a POSIX-style root does not treat as a separator).
    const preview_abs = try std.fmt.allocPrint(allocator, "/workspace/{s}", .{preview_path});
    defer allocator.free(preview_abs);
    const absolute = try std.fmt.allocPrint(allocator, "/workspace/{s}", .{rel});
    defer allocator.free(absolute);

    try workspace.expectResolve(.{ .path = rel, .provenance = "editing.format" }, absolute);
    if (from_file) try workspace.expectRead(.{ .path = rel, .max_bytes = max_session_file_bytes, .provenance = "editing.format.read_source" }, input);
    try workspace.expectWrite(.{ .path = preview_path, .bytes = input, .provenance = "editing.format.preview.write_preview" }, .{ .bytes_written = input.len });
    try workspace.expectResolve(.{ .path = preview_path, .for_output = true, .provenance = "editing.format.preview.resolve_preview" }, preview_abs);
    try runner.expectRun(.{
        .argv = &.{ "zig", "fmt", preview_abs },
        .cwd = "/workspace",
        .timeout_ms = 1000,
        .max_stdout_bytes = core_commands.command_output_limit,
        .max_stderr_bytes = core_commands.command_output_limit,
        .provenance = "editing.format.preview.run",
    }, .{ .exit_code = 0 });
    try workspace.expectRead(.{ .path = preview_path, .max_bytes = max_session_file_bytes, .for_output = true, .provenance = "editing.format.preview.read_formatted" }, formatted_text);
    try workspace.expectDelete(.{ .path = preview_path, .missing_ok = true, .provenance = "editing.format.preview.cleanup" }, .{ .deleted = true });
}

test "formatValue and patchPreviewValue applies leave a file that already holds the result untouched" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    const context = app_context.CoreCommandContext{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zig = "zig" },
        .timeouts = .{ .command_ms = 1000 },
        .zls_state = .{},
        .command_runner = runner.port(),
        .workspace_store = workspace.port(),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tidy = "const x = 1;\n";

    // An already formatted file: the apply succeeds and writes only the
    // preview copy, never the source.
    try expectFormatPreview(&workspace, &runner, "src/main.zig", tidy, tidy, true);
    const formatted = try formatValue(arena.allocator(), context, "src/main.zig", null, true, 1000);
    try std.testing.expect(formatted.object.get("applied").?.bool);
    try std.testing.expect(!formatted.object.get("changed").?.bool);
    try std.testing.expectEqual(@as(usize, 1), workspace.writeCalls().len);

    // Supplied content that formats to what the file already holds is not
    // written either; the file is read to tell.
    try expectFormatPreview(&workspace, &runner, "src/main.zig", "const x=1;\n", tidy, false);
    try workspace.expectRead(.{ .path = "src/main.zig", .max_bytes = max_session_file_bytes, .provenance = "editing.format.apply.read_current" }, tidy);
    const same = try formatValue(arena.allocator(), context, "src/main.zig", "const x=1;\n", true, 1000);
    try std.testing.expect(same.object.get("applied").?.bool);
    try std.testing.expectEqual(@as(usize, 2), workspace.writeCalls().len);

    // Supplied content whose result differs from the file is written.
    try expectFormatPreview(&workspace, &runner, "src/main.zig", "const x=1;\n", tidy, false);
    try workspace.expectRead(.{ .path = "src/main.zig", .max_bytes = max_session_file_bytes, .provenance = "editing.format.apply.read_current" }, "const y = 2;\n");
    try workspace.expectWrite(.{ .path = "src/main.zig", .bytes = tidy, .provenance = "editing.format.apply.write_source", .intent = .source_mutation }, .{ .bytes_written = tidy.len });
    const changed = try formatValue(arena.allocator(), context, "src/main.zig", "const x=1;\n", true, 1000);
    try std.testing.expect(changed.object.get("applied").?.bool);
    try std.testing.expectEqual(@as(usize, 4), workspace.writeCalls().len);

    // A whole-file patch identical to the file is applied without a write.
    try workspace.expectResolve(.{ .path = "src/main.zig", .provenance = "editing.patch_preview.resolve" }, "/workspace/src/main.zig");
    try workspace.expectRead(.{ .path = "src/main.zig", .max_bytes = max_session_file_bytes, .provenance = "editing.patch_preview.read_source" }, tidy);
    const patched = try patchPreviewValue(arena.allocator(), context, "src/main.zig", tidy, true);
    try std.testing.expect(patched.object.get("applied").?.bool);
    try std.testing.expect(!patched.object.get("changed").?.bool);
    try std.testing.expectEqual(@as(usize, 4), workspace.writeCalls().len);
    try workspace.verify();
    try runner.verify();
}
