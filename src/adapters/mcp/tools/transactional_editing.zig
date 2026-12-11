//! Transactional-editing MCP adapters for patch sessions, previews, commits,
//! rollback, and edit history.
//!
//! Source mutation is gated three ways: apply=true is required, the caller must
//! echo back the expected_preimages captured during preview (a hash check that
//! refuses the write if the file changed underneath, guarding against TOCTOU),
//! and apply additionally requests MCP elicitation so the client can confirm.
//! A 2025-era session gets an `elicitation/create` request; a 2026-07-28
//! request gets an `input_required` result asking for the `confirm_apply`
//! input, and only a retry whose verified answer accepts with `confirm: true`
//! writes. When elicitation is unavailable the apply=true + expected_preimages
//! pair remains the fallback safety contract. Generated/vendored paths are
//! routed, not edited.
const std = @import("std");
const command_timeouts = @import("../../../domain/command_timeouts.zig");
const mcp = @import("mcp");

const app_context = @import("../../../app/context.zig");
const ports = @import("../../../app/ports.zig");
const editing = @import("../../../app/usecases/editing/patch_sessions.zig");
const editing_workflows = @import("../../../app/usecases/editing/workflows.zig");
const validation_workflows = @import("../../../app/usecases/validation/workflows.zig");
const validation_adapter = @import("project_intelligence.zig");
const mcp_errors = @import("../errors.zig");
const mcp_result = @import("../result.zig");

/// Reason text surfaced when a client lacks MCP elicitation: apply still proceeds
/// under the apply=true + expected_preimages contract, so this explains why no
/// interactive confirmation was requested rather than signaling a blocked apply.
const elicitation_apply_fallback_reason = "MCP elicitation was unavailable; apply=true and expected_preimages remain the fallback safety contract.";

/// Handles MCP `zigars_patch_session_create` requests by delegating to app logic and shaping owned results/errors.
pub fn zigarsPatchSessionCreate(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var paths = std.ArrayList([]const u8).empty;
    defer paths.deinit(scratch);
    try appendPathTokens(scratch, &paths, argString(args, "files"));
    try appendPatchPaths(scratch, &paths, argString(args, "patch"));
    if (argString(args, "edits")) |raw| try appendEditPaths(scratch, &paths, raw);
    const ctx = context.editing() catch |err| return transactionalError(allocator, "zigars_patch_session_create", "build_app_context", err);
    var result = editing.create(scratch, ctx, .{
        .session_id = try sessionId(scratch, "create", argString(args, "goal"), argString(args, "files"), argString(args, "patch"), argString(args, "edits")),
        .goal = argString(args, "goal"),
        .paths = paths.items,
    }) catch |err| return transactionalError(allocator, "zigars_patch_session_create", "create_session", err);
    defer result.deinit(scratch);
    return structuredScratch(allocator, scratch, try patchSessionCreateValue(scratch, result));
}

/// Handles MCP `zigars_patch_session_preview` requests by delegating to app logic and shaping owned results/errors.
pub fn zigarsPatchSessionPreview(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return patchSessionReplacementTool(allocator, context, args, "zigars_patch_session_preview", false);
}

/// Handles MCP `zigars_patch_session_apply` requests by delegating to app logic and shaping owned results/errors.
pub fn zigarsPatchSessionApply(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return patchSessionReplacementTool(allocator, context, args, "zigars_patch_session_apply", argBool(args, "apply", false));
}

/// Handles MCP `zigars_patch_session_validate` requests by delegating to app logic and shaping owned results/errors.
pub fn zigarsPatchSessionValidate(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const validation_args = try validationArgsFromSessionArgs(scratch, args);
    var parsed = validation_adapter.validationRunRequestFromArgs(scratch, validation_args, timeoutMs(context, args)) catch |err| return transactionalError(allocator, "zigars_patch_session_validate", "parse_validation_request", err);
    defer parsed.deinit(scratch);
    var outcome = editing.validate(scratch, context.validation() catch |err| return transactionalError(allocator, "zigars_patch_session_validate", "build_validation_context", err), parsed.request) catch |err| return transactionalError(allocator, "zigars_patch_session_validate", "run_validation", err);
    defer outcome.deinit(scratch);
    const report = switch (outcome) {
        .ok => |value| value,
        .err => return transactionalError(allocator, "zigars_patch_session_validate", "run_validation", error.ValidationHistoryWriteFailed),
    };
    var obj = std.json.ObjectMap.empty;
    try obj.put(scratch, "kind", .{ .string = "zigars_patch_session_validate" });
    try obj.put(scratch, "schema_version", .{ .integer = editing.schema_version });
    try obj.put(scratch, "session_id", try optionalStringValue(scratch, argString(args, "session_id")));
    try obj.put(scratch, "ok", .{ .bool = report.ok });
    try obj.put(scratch, "validation", try validation_adapter.validationRunValue(scratch, report));
    try obj.put(scratch, "stop_condition", .{ .string = "Treat skipped validation phases as unknown; rollback remains available only for recorded applied sessions." });
    return structuredScratch(allocator, scratch, .{ .object = obj });
}

/// Handles MCP `zigars_patch_session_revert` requests by delegating to app logic and shaping owned results/errors.
pub fn zigarsPatchSessionRevert(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const tool_name = "zigars_patch_session_revert";
    const session_id = argString(args, "session_id") orelse return mcp_errors.missingArgument(allocator, tool_name, "session_id", "recorded patch session id");
    // Revert acts only on records this server wrote. A record supplied by the
    // caller could name any file, any preimage, and any archive, so the former
    // `history` and `history_path` inputs are refused outright, never ignored.
    inline for (.{ "history", "history_path" }) |field| {
        if (argPresent(args, field)) return mcp_errors.invalidArgument(allocator, tool_name, field, "no caller-supplied session history", "unsupported_argument", "Remove this argument. Revert reads only the server-side history that zigars_patch_session_apply apply=true wrote under " ++ editing.history_path_default ++ ".");
    }
    if (!editing.isValidSessionId(session_id)) return invalidSessionId(allocator, tool_name);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var outcome = editing.revert(scratch, context.editing() catch |err| return transactionalError(allocator, tool_name, "build_app_context", err), .{
        .session_id = session_id,
        .apply = argBool(args, "apply", false),
    }) catch |err| return transactionalError(allocator, tool_name, "revert_session", err);
    defer outcome.deinit(scratch);
    return switch (outcome) {
        .ok => |result| structuredScratch(allocator, scratch, try patchSessionRevertValue(scratch, result)),
        .err => |failure| sessionNotRevertible(allocator, session_id, failure),
    };
}

/// Handles MCP `zig_generated_file_trace` requests by delegating to app logic and shaping owned results/errors.
pub fn zigGeneratedFileTrace(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const path = argString(args, "path") orelse return mcp_errors.missingArgument(allocator, "zig_generated_file_trace", "path", "workspace-relative path");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    return structuredScratch(allocator, scratch, editing_workflows.generatedFileTraceValue(scratch, context.editing() catch |err| return transactionalError(allocator, "zig_generated_file_trace", "build_app_context", err), path) catch |err| return transactionalError(allocator, "zig_generated_file_trace", "run_workflow", err));
}

/// Handles MCP `zigars_edit_policy_check` requests by delegating to app logic and shaping owned results/errors.
pub fn zigarsEditPolicyCheck(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var paths = std.ArrayList([]const u8).empty;
    defer paths.deinit(scratch);
    try appendPathTokens(scratch, &paths, argString(args, "files"));
    try appendPatchPaths(scratch, &paths, argString(args, "patch"));
    // Policy is decided on what each path resolves to inside the workspace,
    // which takes the workspace store.
    const ctx = context.editing() catch |err| return transactionalError(allocator, "zigars_edit_policy_check", "build_app_context", err);
    return structuredScratch(allocator, scratch, editing_workflows.editPolicyCheckValue(scratch, ctx, paths.items) catch |err| return transactionalError(allocator, "zigars_edit_policy_check", "run_workflow", err));
}

/// Handles MCP `zigars_generated_route` requests by delegating to app logic and shaping owned results/errors.
pub fn zigarsGeneratedRoute(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const path = argString(args, "path") orelse return mcp_errors.missingArgument(allocator, "zigars_generated_route", "path", "workspace-relative generated or vendored path");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    return structuredScratch(allocator, scratch, editing_workflows.generatedRouteValue(scratch, context.editing() catch |err| return transactionalError(allocator, "zigars_generated_route", "build_app_context", err), path, argString(args, "goal")) catch |err| return transactionalError(allocator, "zigars_generated_route", "run_workflow", err));
}

/// Handles MCP `zig_organize_imports` requests by delegating to app logic and shaping owned results/errors.
pub fn zigOrganizeImports(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, "zig_organize_imports", "file", "workspace-relative Zig file");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    return structuredScratch(allocator, scratch, editing_workflows.organizeImportsValue(scratch, context.editing() catch |err| return transactionalError(allocator, "zig_organize_imports", "build_app_context", err), file, argBool(args, "apply", false)) catch |err| return transactionalError(allocator, "zig_organize_imports", "run_workflow", err));
}

/// Handles MCP `zig_update_imports` requests by delegating to app logic and shaping owned results/errors.
pub fn zigUpdateImports(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const old_import = argString(args, "old_import") orelse return mcp_errors.missingArgument(allocator, "zig_update_imports", "old_import", "existing @import string");
    const new_import = argString(args, "new_import") orelse return mcp_errors.missingArgument(allocator, "zig_update_imports", "new_import", "replacement @import string");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(scratch);
    try appendPathTokens(scratch, &files, argString(args, "files"));
    if (argString(args, "file")) |file| try appendUniqueString(scratch, &files, file);
    if (files.items.len == 0) return mcp_errors.missingArgument(allocator, "zig_update_imports", "files", "one or more Zig files");
    return structuredScratch(allocator, scratch, editing_workflows.updateImportsValue(scratch, context.editing() catch |err| return transactionalError(allocator, "zig_update_imports", "build_app_context", err), files.items, old_import, new_import, argBool(args, "apply", false)) catch |err| return transactionalError(allocator, "zig_update_imports", "run_workflow", err));
}

/// Handles MCP `zig_move_decl` requests by delegating to app logic and shaping owned results/errors.
pub fn zigMoveDecl(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const source_file = argString(args, "source_file") orelse return mcp_errors.missingArgument(allocator, "zig_move_decl", "source_file", "workspace-relative source file");
    const target_file = argString(args, "target_file") orelse return mcp_errors.missingArgument(allocator, "zig_move_decl", "target_file", "workspace-relative target file");
    const name = argString(args, "name") orelse return mcp_errors.missingArgument(allocator, "zig_move_decl", "name", "top-level declaration name");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    return structuredScratch(allocator, scratch, editing_workflows.moveDeclValue(scratch, context.editing() catch |err| return transactionalError(allocator, "zig_move_decl", "build_app_context", err), source_file, target_file, name, argBool(args, "apply", false)) catch |err| return transactionalError(allocator, "zig_move_decl", "run_workflow", err));
}

/// Handles MCP `zig_extract_decl` requests by delegating to app logic and shaping owned results/errors.
pub fn zigExtractDecl(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, "zig_extract_decl", "file", "workspace-relative source file");
    const target_file = argString(args, "target_file") orelse return mcp_errors.missingArgument(allocator, "zig_extract_decl", "target_file", "workspace-relative target file");
    const start_line = argInt(args, "start_line", 0);
    const end_line = argInt(args, "end_line", 0);
    const first_line = lineNumber(start_line);
    const last_line = lineNumber(end_line);
    if (first_line == null or last_line == null or last_line.? < first_line.?) return mcp_errors.invalidArgument(allocator, "zig_extract_decl", "start_line/end_line", "1-based inclusive line range", "invalid_range", "Provide start_line >= 1 and end_line >= start_line.");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    return structuredScratch(allocator, scratch, editing_workflows.extractDeclValue(scratch, context.editing() catch |err| return transactionalError(allocator, "zig_extract_decl", "build_app_context", err), file, target_file, first_line.?, last_line.?, argBool(args, "apply", false)) catch |err| return transactionalError(allocator, "zig_extract_decl", "run_workflow", err));
}

/// Converts a client line number to an index type; null unless it is >= 1 and
/// representable, so no caller integer reaches an unchecked cast.
fn lineNumber(value: i64) ?usize {
    if (value < 1) return null;
    return std.math.cast(usize, value);
}

/// Handles patch-session preview/apply requests that share replacement parsing.
fn patchSessionReplacementTool(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value, tool_name: []const u8, apply: bool) mcp.tools.ToolError!mcp.tools.ToolResult {
    const raw_edits = argString(args, "edits") orelse return mcp_errors.missingArgument(allocator, tool_name, "edits", "JSON array of {file, content} replacements");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, raw_edits, .{}) catch return mcp_errors.invalidArgument(allocator, tool_name, "edits", "valid JSON array or object", "invalid_json", "Pass edits as JSON, for example [{\"file\":\"src/main.zig\",\"content\":\"...\"}].");
    defer parsed.deinit();
    var replacements = std.ArrayList(editing.Replacement).empty;
    defer replacements.deinit(scratch);
    try collectReplacements(scratch, &replacements, parsed.value);
    const expected = parseExpectedPreimages(scratch, argString(args, "expected_preimages")) catch |err| return expectedPreimagesError(allocator, tool_name, err);
    const editing_context = context.editing() catch |err| return transactionalError(allocator, tool_name, "build_app_context", err);
    const session_id_value = if (argString(args, "session_id")) |id| id else try sessionId(scratch, tool_name, argString(args, "goal"), null, null, raw_edits);
    // The id names the session's archive directory; refuse a bad one before
    // the client is asked to confirm anything.
    if (!editing.isValidSessionId(session_id_value)) return invalidSessionId(allocator, tool_name);
    var elicitation_response: ?ports.ProtocolResponse = null;
    if (apply) {
        // Ask the client to confirm before any write. Only a positive decision
        // proceeds; a decline/cancel/timeout returns a non-applied result so the
        // source files are never touched. An absent client falls through (the
        // expected_preimages check is then the sole guard).
        const binding = try applyConfirmationBinding(scratch, session_id_value, replacements.items, expected);
        elicitation_response = requestApplyElicitation(scratch, editing_context.protocol_client, session_id_value, replacements.items.len, binding);
        if (elicitationBlocksApply(elicitation_response.?)) {
            return structuredScratch(allocator, scratch, try applyDeclinedValue(scratch, session_id_value, expected, elicitation_response.?));
        }
    }
    var result = editing.replacementSession(scratch, editing_context, .{
        .operation = if (apply) .apply else .preview,
        .session_id = session_id_value,
        .goal = argString(args, "goal"),
        .replacements = replacements.items,
        .expected_preimages = expected,
        .apply = apply,
    }) catch |err| return transactionalError(allocator, tool_name, "build_session", err);
    defer result.deinit(scratch);
    return structuredScratch(allocator, scratch, try patchSessionReplacementValue(scratch, result, elicitation_response));
}

/// Returns an allocator-owned JSON value for patch session create.
fn patchSessionCreateValue(allocator: std.mem.Allocator, result: editing.CreateResult) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var files = std.json.Array.init(allocator);
    for (result.files) |file| {
        try files.append(switch (file) {
            .ok => |state| try sessionFileStateValue(allocator, state),
            .err => |failure| try pathFailureNameValue(allocator, failure.file, failure.error_name),
        });
    }
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zigars_patch_session_create" });
    try obj.put(allocator, "schema_version", .{ .integer = editing.schema_version });
    try obj.put(allocator, "session_id", try ownedString(allocator, result.session_id));
    try obj.put(allocator, "goal", try optionalStringValue(allocator, result.goal));
    try obj.put(allocator, "status", .{ .string = "created" });
    try obj.put(allocator, "safe_to_edit", .{ .bool = result.safe_to_edit });
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "expected_preimages", try expectedPreimagesValue(allocator, result.expected_preimages));
    try obj.put(allocator, "next_action", try nextToolValue(allocator, if (result.safe_to_edit) "zigars_patch_session_preview" else "zigars_generated_route", if (result.safe_to_edit) "preview replacement content before applying" else "route generated or vendored paths to source/regeneration"));
    try obj.put(allocator, "limitations", .{ .string = "Session creation captures current file identity and policy only; no source writes or validation commands have run." });
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for patch session replacement.
fn patchSessionReplacementValue(allocator: std.mem.Allocator, result: editing.ReplacementResult, elicitation_response: ?ports.ProtocolResponse) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var files = std.json.Array.init(allocator);
    for (result.files) |file| try files.append(try replacementFileValue(allocator, file));
    if (result.blocked) return applyBlockedValue(allocator, result.session_id, files, result.expected_preimages, elicitation_response);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = result.operation.kind() });
    try obj.put(allocator, "schema_version", .{ .integer = editing.schema_version });
    try obj.put(allocator, "session_id", try ownedString(allocator, result.session_id));
    try obj.put(allocator, "goal", try optionalStringValue(allocator, result.goal));
    try obj.put(allocator, "applied", .{ .bool = result.applied });
    try obj.put(allocator, "requires_apply", .{ .bool = result.requires_apply });
    try obj.put(allocator, "safe_to_apply", .{ .bool = result.safe_to_apply });
    try obj.put(allocator, "changed_file_count", .{ .integer = @intCast(result.changed_file_count) });
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "expected_preimages", try expectedPreimagesValue(allocator, result.expected_preimages));
    try obj.put(allocator, "history_path", .{ .string = editing.history_path_default });
    try obj.put(allocator, "limitations", .{ .string = "Apply requires expected_preimages from preview and refuses generated/vendor paths; validation must be run separately or through zigars_patch_session_validate." });
    if (result.operation == .apply) try putElicitationMetadata(allocator, &obj, elicitation_response);
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for patch session revert.
fn patchSessionRevertValue(allocator: std.mem.Allocator, result: editing.RevertResult) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var files = std.json.Array.init(allocator);
    for (result.files) |file| try files.append(try revertFileValue(allocator, file));
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zigars_patch_session_revert" });
    try obj.put(allocator, "schema_version", .{ .integer = editing.schema_version });
    try obj.put(allocator, "session_id", try ownedString(allocator, result.session_id));
    try obj.put(allocator, "applied", .{ .bool = result.applied });
    try obj.put(allocator, "requires_apply", .{ .bool = result.requires_apply });
    try obj.put(allocator, "safe_to_revert", .{ .bool = result.safe_to_revert });
    try obj.put(allocator, "files", .{ .array = files });
    // `records` lists the applies this result is about, newest first; `record`
    // stays as the newest of them for callers that read a single record.
    var records = std.json.Array.init(allocator);
    for (result.records) |record| try records.append(try sessionRecordValue(allocator, record));
    try obj.put(allocator, "record", if (result.records.len > 0) try sessionRecordValue(allocator, result.records[0]) else .null);
    try obj.put(allocator, "records", .{ .array = records });
    try obj.put(allocator, "remaining_records", countValue(result.remaining_records));
    try obj.put(allocator, "remaining_reason", try optionalStringValue(allocator, result.remaining_reason));
    try obj.put(allocator, "remaining_file", try optionalStringValue(allocator, result.remaining_file));
    // The bounded history dropped the session's oldest applies: they are not
    // in `records` and this revert cannot undo them.
    try obj.put(allocator, "history_truncated", .{ .bool = result.history_truncated });
    try obj.put(allocator, "history_path", .{ .string = editing.history_path_default });
    try obj.put(allocator, "limitations", .{ .string = "Rollback acts only on applies recorded in the server-side history and restores only files whose current hash still equals the recorded session output hash; unrelated edits, non-editable paths, and missing or altered preimage archives block the revert. A session applied several times is undone newest apply first." });
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for session file state.
fn sessionFileStateValue(allocator: std.mem.Allocator, state: editing.SessionFileState) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "file", try ownedString(allocator, state.file));
    try obj.put(allocator, "preimage_identity", try identityValue(allocator, state.preimage_identity));
    try obj.put(allocator, "policy", try policyValue(allocator, state.policy));
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for replacement file.
fn replacementFileValue(allocator: std.mem.Allocator, file: editing.ReplacementFile) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "file", try ownedString(allocator, file.file));
    try obj.put(allocator, "changed", .{ .bool = file.changed });
    try obj.put(allocator, "preimage_identity", try identityValue(allocator, file.preimage_identity));
    try obj.put(allocator, "updated_identity", try identityValue(allocator, file.updated_identity));
    try obj.put(allocator, "policy", try policyValue(allocator, file.policy));
    try obj.put(allocator, "expected_preimage_matched", .{ .bool = file.expected_preimage_matched });
    // Advisory for caller-authored content: reported, never a reason to refuse.
    var syntax = std.json.ObjectMap.empty;
    try syntax.put(allocator, "status", .{ .string = file.syntax.status.text() });
    try syntax.put(allocator, "errors_before", if (file.syntax.errors_before) |count| countValue(count) else .null);
    try syntax.put(allocator, "errors_after", if (file.syntax.errors_after) |count| countValue(count) else .null);
    try obj.put(allocator, "syntax_check", .{ .object = syntax });
    try obj.put(allocator, "diff", try ownedString(allocator, file.diff));
    return .{ .object = obj };
}

/// JSON integer for a count, saturating at the largest JSON-native integer.
fn countValue(count: u64) std.json.Value {
    return .{ .integer = std.math.cast(i64, count) orelse std.math.maxInt(i64) };
}

/// Returns an allocator-owned JSON value for revert file.
fn revertFileValue(allocator: std.mem.Allocator, file: editing.RevertFile) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "file", try ownedString(allocator, file.file));
    try obj.put(allocator, "safe_to_revert", .{ .bool = file.safe_to_revert });
    try obj.put(allocator, "current_matches_session_output", .{ .bool = file.current_matches_session_output });
    try obj.put(allocator, "current_identity", if (file.current_identity) |identity| try identityValue(allocator, identity) else .null);
    try obj.put(allocator, "target_preimage_identity", try identityValue(allocator, file.target_preimage_identity));
    try obj.put(allocator, "preimage_content_path", try optionalStringValue(allocator, file.preimage_content_path));
    try obj.put(allocator, "would_delete", .{ .bool = file.would_delete });
    try obj.put(allocator, "action", .{ .string = file.action.text() });
    try obj.put(allocator, "blocked_reason", try optionalStringValue(allocator, file.blocked_reason));
    try obj.put(allocator, "diff", try ownedString(allocator, file.diff));
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for session record.
fn sessionRecordValue(allocator: std.mem.Allocator, record: editing.SessionRecord) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var files = std.json.Array.init(allocator);
    for (record.files) |file| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "file", try ownedString(allocator, file.file));
        try item.put(allocator, "preimage_identity", try identityValue(allocator, file.preimage_identity));
        try item.put(allocator, "updated_identity", try identityValue(allocator, file.updated_identity));
        try item.put(allocator, "preimage_content_path", try optionalStringValue(allocator, file.preimage_content_path));
        try files.append(.{ .object = item });
    }
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zigars_patch_session_record" });
    try obj.put(allocator, "schema_version", .{ .integer = editing.schema_version });
    try obj.put(allocator, "session_id", try ownedString(allocator, record.session_id));
    try obj.put(allocator, "apply_seq", countValue(record.apply_seq));
    try obj.put(allocator, "goal", try optionalStringValue(allocator, record.goal));
    try obj.put(allocator, "recorded_unix_ms", .{ .integer = record.recorded_unix_ms });
    try obj.put(allocator, "files", .{ .array = files });
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for identity.
fn identityValue(allocator: std.mem.Allocator, identity: editing.Identity) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "exists", .{ .bool = identity.exists });
    try obj.put(allocator, "bytes", .{ .integer = @intCast(identity.bytes) });
    try obj.put(allocator, "sha256", if (identity.sha256) |hash| try ownedString(allocator, hash) else .null);
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for expected preimages.
fn expectedPreimagesValue(allocator: std.mem.Allocator, expected: []const editing.ExpectedPreimage) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var array = std.json.Array.init(allocator);
    for (expected) |item| {
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "file", try ownedString(allocator, item.file));
        try obj.put(allocator, "exists", .{ .bool = item.identity.exists });
        try obj.put(allocator, "bytes", .{ .integer = @intCast(item.identity.bytes) });
        try obj.put(allocator, "sha256", if (item.identity.sha256) |hash| try ownedString(allocator, hash) else .null);
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

/// Returns an allocator-owned JSON value for policy.
fn policyValue(allocator: std.mem.Allocator, policy: editing.PathPolicy) !std.json.Value {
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

/// Returns an allocator-owned JSON value for apply blocked.
fn applyBlockedValue(allocator: std.mem.Allocator, session_id: []const u8, files: std.json.Array, expected_preimages: []const editing.ExpectedPreimage, elicitation_response: ?ports.ProtocolResponse) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zigars_patch_session_apply" });
    try obj.put(allocator, "schema_version", .{ .integer = editing.schema_version });
    try obj.put(allocator, "session_id", try ownedString(allocator, session_id));
    try obj.put(allocator, "applied", .{ .bool = false });
    try obj.put(allocator, "safe_to_apply", .{ .bool = false });
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "expected_preimages", try expectedPreimagesValue(allocator, expected_preimages));
    try obj.put(allocator, "resolution", .{ .string = "Re-run preview, pass its expected_preimages unchanged, and avoid generated or vendored paths." });
    try putElicitationMetadata(allocator, &obj, elicitation_response);
    return .{ .object = obj };
}

/// Returns a non-applied patch-session result when client elicitation blocks the source write.
fn applyDeclinedValue(allocator: std.mem.Allocator, session_id: []const u8, expected_preimages: []const editing.ExpectedPreimage, response: ports.ProtocolResponse) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const files = std.json.Array.init(allocator);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zigars_patch_session_apply" });
    try obj.put(allocator, "schema_version", .{ .integer = editing.schema_version });
    try obj.put(allocator, "session_id", try ownedString(allocator, session_id));
    try obj.put(allocator, "applied", .{ .bool = false });
    try obj.put(allocator, "requires_apply", .{ .bool = true });
    try obj.put(allocator, "safe_to_apply", .{ .bool = false });
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "expected_preimages", try expectedPreimagesValue(allocator, expected_preimages));
    try obj.put(allocator, "resolution", .{ .string = "Client elicitation did not accept the apply request; no source file was changed." });
    try putElicitationMetadata(allocator, &obj, response);
    return .{ .object = obj };
}

/// Decides whether an elicitation response should block the apply. When the
/// client does not support elicitation we do NOT block (the expected_preimages
/// contract still guards the write); when it is supported, only an explicit
/// `accepted` proceeds, so a malformed/timed-out/declined response blocks.
fn elicitationBlocksApply(response: ports.ProtocolResponse) bool {
    if (!response.supported or response.status == .unsupported) return false;
    return response.status != .accepted;
}

/// `inputRequests` key of the apply confirmation in an MCP 2026-07-28
/// `input_required` result.
pub const confirm_apply_input_key = "confirm_apply";

/// The arguments an apply confirmation is bound to: the session id and every
/// edited file with the digest of its new content and its expected preimage.
/// A 2026-07-28 confirmation only counts on a retry with this same binding.
/// Fields are length-prefixed so different argument sets never collide.
fn applyConfirmationBinding(allocator: std.mem.Allocator, session_id: []const u8, replacements: []const editing.Replacement, expected: []const editing.ExpectedPreimage) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    try out.print(allocator, "zigars_patch_session_apply;{d}:{s};{d}", .{ session_id.len, session_id, replacements.len });
    for (replacements) |replacement| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(replacement.content, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        try out.print(allocator, ";{d}:{s}={s}", .{ replacement.file.len, replacement.file, &hex });
    }
    try out.print(allocator, ";{d}", .{expected.len});
    for (expected) |preimage| {
        const hash = preimage.identity.sha256 orelse "";
        try out.print(allocator, ";{d}:{s}={d}/{d}/{d}:{s}", .{ preimage.file.len, preimage.file, @intFromBool(preimage.identity.exists), preimage.identity.bytes, hash.len, hash });
    }
    return out.toOwnedSlice(allocator);
}

/// Requests client confirmation for a source-mutating patch-session apply via
/// MCP elicitation/create (for a 2026-07-28 request, as the `confirm_apply`
/// input of an `input_required` result bound to `binding`). A null client
/// returns an `unsupported` response (apply falls back to the preimage
/// contract). Any failure while building the request returns a `malformed`
/// response, which blocks the apply: confirmation failures fail closed rather
/// than silently proceeding with the write.
fn requestApplyElicitation(allocator: std.mem.Allocator, client: ?ports.ProtocolClient, session_id: []const u8, file_count: usize, binding: []const u8) ports.ProtocolResponse {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const protocol_client = client orelse return .{
        .supported = false,
        .used = false,
        .status = .unsupported,
        .unavailable_reason = elicitation_apply_fallback_reason,
    };
    const params = applyElicitationParams(allocator, session_id, file_count) catch return protocolFailureResponse();
    return protocol_client.request(allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = params,
        .input_key = confirm_apply_input_key,
        .binding = binding,
        .confirm_field = "confirm",
    }) catch |err| switch (err) {
        error.OutOfMemory => protocolFailureResponse(),
        else => .{
            .supported = true,
            .used = false,
            .status = .timeout,
            .unavailable_reason = "MCP elicitation request failed before a client response was available.",
        },
    };
}

/// `_meta` key carrying the patch session an apply elicitation asks about.
pub const patch_session_meta_key = "dev.zigars/patchSession";

/// Builds form-mode `elicitation/create` params for a patch-session apply. The
/// session id and file count are spelled out in `message` for the person
/// answering and carried for clients under `_meta["dev.zigars/patchSession"]`;
/// the params hold no fields the MCP schema does not define.
fn applyElicitationParams(allocator: std.mem.Allocator, session_id: []const u8, file_count: usize) !std.json.Value {
    var params = std.json.ObjectMap.empty;
    try params.put(allocator, "mode", .{ .string = "form" });
    const message = try std.fmt.allocPrint(allocator, "Apply zigars patch session {s} to {d} workspace source file{s}?", .{ session_id, file_count, if (file_count == 1) "" else "s" });
    try params.put(allocator, "message", .{ .string = message });
    var requested_schema = std.json.ObjectMap.empty;
    try requested_schema.put(allocator, "type", .{ .string = "object" });
    var properties = std.json.ObjectMap.empty;
    var confirm = std.json.ObjectMap.empty;
    try confirm.put(allocator, "type", .{ .string = "boolean" });
    try confirm.put(allocator, "description", .{ .string = "Set true to permit this apply=true source mutation." });
    try properties.put(allocator, "confirm", .{ .object = confirm });
    try requested_schema.put(allocator, "properties", .{ .object = properties });
    var required = std.json.Array.init(allocator);
    try required.append(.{ .string = "confirm" });
    try requested_schema.put(allocator, "required", .{ .array = required });
    try params.put(allocator, "requestedSchema", .{ .object = requested_schema });
    var session = std.json.ObjectMap.empty;
    try session.put(allocator, "session_id", .{ .string = session_id });
    try session.put(allocator, "changed_file_count", .{ .integer = @intCast(file_count) });
    var meta = std.json.ObjectMap.empty;
    try meta.put(allocator, patch_session_meta_key, .{ .object = session });
    try params.put(allocator, "_meta", .{ .object = meta });
    return .{ .object = params };
}

/// Fail-closed response for local allocation/construction failures: status
/// `.malformed` with `supported = true` so elicitationBlocksApply blocks the
/// apply instead of letting a build error open an unconfirmed write path.
fn protocolFailureResponse() ports.ProtocolResponse {
    return .{
        .supported = true,
        .used = false,
        .status = .malformed,
        .unavailable_reason = "MCP elicitation request could not be constructed.",
    };
}

/// Adds elicitation status metadata to apply outputs.
fn putElicitationMetadata(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, response: ?ports.ProtocolResponse) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const protocol_response = response orelse ports.ProtocolResponse{
        .supported = false,
        .used = false,
        .status = .unsupported,
        .unavailable_reason = elicitation_apply_fallback_reason,
    };
    try obj.put(allocator, "elicitation_used", .{ .bool = protocol_response.used });
    try obj.put(allocator, "elicitation_status", .{ .string = protocolStatusName(protocol_response.status) });
    if (protocol_response.unavailable_reason.len > 0) {
        try obj.put(allocator, "elicitation_unavailable_reason", .{ .string = protocol_response.unavailable_reason });
    }
}

/// Stable JSON spelling for protocol helper status.
fn protocolStatusName(status: ports.ProtocolResponseStatus) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (status) {
        .accepted => "accepted",
        .declined => "declined",
        .cancelled => "cancelled",
        .malformed => "malformed",
        .timeout => "timeout",
        .unsupported => "unsupported",
        .error_response => "error_response",
        .input_required => "input_required",
    };
}

/// Parses the caller's expected_preimages JSON (file + identity hash per entry)
/// used to detect drift before apply. Absent input yields an empty slice.
/// Text that is not JSON, anything that is not an array of objects, and a
/// `bytes` count that is negative or not representable are all rejected as
/// InvalidArguments; no caller integer is cast unchecked.
fn parseExpectedPreimages(allocator: std.mem.Allocator, raw: ?[]const u8) error{ OutOfMemory, InvalidArguments }![]const editing.ExpectedPreimage {
    // Normalize input here so downstream paths can rely on validated shape.
    const text = raw orelse return &.{};
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidArguments,
    };
    defer parsed.deinit();
    const array = switch (parsed.value) {
        .array => |items| items,
        else => return error.InvalidArguments,
    };
    var out = std.ArrayList(editing.ExpectedPreimage).empty;
    for (array.items) |item| {
        const obj = switch (item) {
            .object => |value| value,
            else => return error.InvalidArguments,
        };
        try out.append(allocator, .{
            .file = try allocator.dupe(u8, stringField(obj, "file") orelse return error.InvalidArguments),
            .identity = .{
                .exists = boolField(obj, "exists") orelse false,
                .bytes = std.math.cast(usize, integerField(obj, "bytes") orelse 0) orelse return error.InvalidArguments,
                .sha256 = switch (obj.get("sha256") orelse .null) {
                    .string => |hash| try allocator.dupe(u8, hash),
                    else => null,
                },
            },
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Collects replacements into the caller-provided output list.
fn collectReplacements(allocator: std.mem.Allocator, replacements: *std.ArrayList(editing.Replacement), value: std.json.Value) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    switch (value) {
        .array => |array| for (array.items) |item| try appendReplacement(allocator, replacements, item),
        .object => |obj| {
            if (obj.get("files")) |files| {
                const array = switch (files) {
                    .array => |a| a,
                    else => return error.InvalidArguments,
                };
                for (array.items) |item| try appendReplacement(allocator, replacements, item);
            } else try appendReplacement(allocator, replacements, value);
        },
        else => return error.InvalidArguments,
    }
}

/// Appends replacement to the caller-provided output list.
fn appendReplacement(allocator: std.mem.Allocator, replacements: *std.ArrayList(editing.Replacement), value: std.json.Value) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    const obj = switch (value) {
        .object => |o| o,
        else => return error.InvalidArguments,
    };
    try replacements.append(allocator, .{
        .file = stringField(obj, "file") orelse stringField(obj, "path") orelse return error.InvalidArguments,
        .content = stringField(obj, "content") orelse return error.InvalidArguments,
    });
}

/// Copies validation-related fields from session arguments into a new JSON object.
fn validationArgsFromSessionArgs(allocator: std.mem.Allocator, args: ?std.json.Value) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    inline for (.{ "mode", "changed_files", "diff", "goal", "output" }) |field| {
        if (argString(args, field)) |value| try obj.put(allocator, field, try ownedString(allocator, value));
    }
    inline for (.{ "include_semantic", "stop_on_failure", "apply" }) |field| {
        if (argBoolOptional(args, field)) |value| try obj.put(allocator, field, .{ .bool = value });
    }
    if (argIntOptional(args, "timeout_ms")) |value| try obj.put(allocator, "timeout_ms", .{ .integer = value });
    if (obj.get("changed_files") == null) {
        var paths = std.ArrayList([]const u8).empty;
        defer paths.deinit(allocator);
        if (argString(args, "edits")) |raw| try appendEditPaths(allocator, &paths, raw);
        if (paths.items.len > 0) try obj.put(allocator, "changed_files", try joinedStringsValue(allocator, paths.items));
    }
    return .{ .object = obj };
}

/// Appends edit paths to the caller-provided output list.
fn appendEditPaths(allocator: std.mem.Allocator, paths: *std.ArrayList([]const u8), raw_edits: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_edits, .{}) catch return;
    defer parsed.deinit();
    var replacements = std.ArrayList(editing.Replacement).empty;
    defer replacements.deinit(allocator);
    try collectReplacements(allocator, &replacements, parsed.value);
    for (replacements.items) |replacement| try appendUniqueString(allocator, paths, replacement.file);
}

/// Appends path tokens to the caller-provided output list.
fn appendPathTokens(allocator: std.mem.Allocator, paths: *std.ArrayList([]const u8), maybe_text: ?[]const u8) !void {
    const text = maybe_text orelse return;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n,");
    while (it.next()) |path| try appendUniqueString(allocator, paths, path);
}

/// Extracts touched file paths from a unified diff by reading its `+++ b/` and
/// `--- a/` header lines (the 6-char prefix is stripped). Used to learn which
/// files a patch affects so they can be policy-checked before any edit.
fn appendPatchPaths(allocator: std.mem.Allocator, paths: *std.ArrayList([]const u8), maybe_patch: ?[]const u8) !void {
    const patch = maybe_patch orelse return;
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "+++ b/")) try appendUniqueString(allocator, paths, line[6..]);
        if (std.mem.startsWith(u8, line, "--- a/")) try appendUniqueString(allocator, paths, line[6..]);
    }
}

/// Appends unique string to the caller-provided output list.
fn appendUniqueString(allocator: std.mem.Allocator, values: *std.ArrayList([]const u8), value: []const u8) !void {
    for (values.items) |existing| if (std.mem.eql(u8, existing, value)) return;
    try values.append(allocator, try allocator.dupe(u8, value));
}

/// Derives a deterministic session id by hashing the prefix plus goal and edit
/// inputs, so an unchanged request yields the same id across calls without the
/// server retaining session state. Used only when the caller omits session_id.
fn sessionId(allocator: std.mem.Allocator, prefix: []const u8, goal: ?[]const u8, a: ?[]const u8, b: ?[]const u8, c: ?[]const u8) ![]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var seed = std.ArrayList(u8).empty;
    defer seed.deinit(allocator);
    try seed.appendSlice(allocator, prefix);
    if (goal) |value| try seed.appendSlice(allocator, value);
    if (a) |value| try seed.appendSlice(allocator, value);
    if (b) |value| try seed.appendSlice(allocator, value);
    if (c) |value| try seed.appendSlice(allocator, value);
    const hex = try sha256Hex(allocator, seed.items);
    return std.fmt.allocPrint(allocator, "session-{s}", .{hex[0..16]});
}

/// Returns a structured MCP result while matching callbacks that pass scratch arenas.
fn structuredScratch(allocator: std.mem.Allocator, scratch: std.mem.Allocator, value: std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    _ = scratch;
    return mcp_result.structured(allocator, value);
}

/// Maps transactional error failures to structured MCP errors.
fn transactionalError(allocator: std.mem.Allocator, tool_name: []const u8, phase: []const u8, err: anyerror) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.InvalidArguments) return mcp_errors.invalidArgument(allocator, tool_name, null, "valid transactional editing arguments", "invalid", "Inspect the tool inputSchema and retry with supported arguments.");
    if (err == error.InvalidSessionId) return invalidSessionId(allocator, tool_name);
    if (err == error.GoalTooLong) return mcp_errors.invalidArgument(allocator, tool_name, "goal", std.fmt.comptimePrint("at most {d} bytes", .{editing.max_goal_len}), "too_long", "The goal is stored in the session's history record; shorten it and retry.");
    if (err == error.DuplicateEditTarget) return mcp_errors.invalidArgument(allocator, tool_name, "edits", "each workspace file at most once", "duplicate_file", "Two edits resolve to the same workspace file (for example src/a.zig and ./src/a.zig, or a symlink to it). Merge them into one replacement and retry.");
    if (err == error.SameSourceAndTarget) return mcp_errors.invalidArgument(allocator, tool_name, "target_file", "a file other than the source file", "same_file", "Source and target resolve to the same workspace file; choose a different target_file.");
    if (err == error.DeclarationNotFound) return mcp_errors.invalidArgument(allocator, tool_name, "name", "name of a top-level declaration in the source file", "not_found", "The source file has no top-level declaration with this name. Check the name with zig_document_symbols and retry.");
    if (err == error.PathOutsideWorkspace or err == error.PathTooLong or err == error.EmptyPath) return mcp_errors.workspacePath(allocator, tool_name, "", "", err);
    const known = knownFailure(err);
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = "transactional_editing",
        .phase = phase,
        .code = known.code,
        .category = known.category,
        .resolution = known.resolution,
    }, err);
}

/// Error code, category, and resolution reported for one failure.
const FailureShape = struct {
    code: []const u8 = "transactional_editing_failed",
    category: []const u8 = "transactional_editing",
    resolution: []const u8 = "Inspect structured fields, fix invalid arguments or workspace state, then retry.",
};

/// Shapes the failures callers can act on specifically; everything else keeps
/// the generic transactional-editing shape.
fn knownFailure(err: anyerror) FailureShape {
    return switch (err) {
        error.FileNotFound, error.NotFound => .{
            .code = "file_not_found",
            .category = "filesystem",
            .resolution = "The file does not exist in the workspace. This tool only rewrites existing files; nothing was created or changed.",
        },
        error.SourceTooDeeplyNested => .{
            .code = "source_too_deeply_nested",
            .resolution = "The file nests deeper than this tool analyzes safely, so nothing was changed. Edit it manually.",
        },
        error.CorruptSessionHistory => .{
            .code = "patch_session_history_corrupt",
            .resolution = "A record of this session in " ++ editing.history_path_default ++ " cannot be read, so revert refuses to act on it. Nothing was changed; restore the files manually from the session's preimage archive.",
        },
        error.PatchSessionHistoryTooLarge => .{
            .code = "patch_session_history_too_large",
            .resolution = "This apply's history record exceeds the history size bound, so nothing was written. Split the edit into smaller sessions.",
        },
        error.PatchSessionPartiallyApplied => .{
            .code = "patch_session_partially_applied",
            .resolution = "A source write failed and the automatic rollback failed too. The session record and every preimage were saved before the first write: fix the filesystem problem, then run zigars_patch_session_revert with this session_id and apply=true to restore the files that were written.",
        },
        error.PatchSessionPartiallyReverted => .{
            .code = "patch_session_partially_reverted",
            .resolution = "A revert write failed and undoing the files already reverted failed too. The session records stay open: fix the filesystem problem, then preview zigars_patch_session_revert again to see which files remain.",
        },
        error.EditPartiallyApplied => .{
            .code = "edit_partially_applied",
            .resolution = "A source write failed and restoring the files already written failed too. Inspect the affected files with your version control before retrying.",
        },
        else => .{},
    };
}

/// Argument error for a session id that is not a single safe path component.
fn invalidSessionId(allocator: std.mem.Allocator, tool_name: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    return mcp_errors.invalidArgument(allocator, tool_name, "session_id", std.fmt.comptimePrint("1-{d} characters from letters, digits, '.', '_' and '-', with no '..' and no path separators", .{editing.max_session_id_len}), "invalid_session_id", "Use the session_id returned by zigars_patch_session_create or preview, or choose one made of the allowed characters.");
}

/// Argument error for an expected_preimages value that cannot be used.
fn expectedPreimagesError(allocator: std.mem.Allocator, tool_name: []const u8, err: error{ OutOfMemory, InvalidArguments }) mcp.tools.ToolError!mcp.tools.ToolResult {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidArguments => mcp_errors.invalidArgument(allocator, tool_name, "expected_preimages", "JSON array of {file, exists, bytes, sha256} objects with a non-negative bytes count", "invalid_expected_preimages", "Pass the expected_preimages array returned by zigars_patch_session_preview unchanged."),
    };
}

/// Returns the MCP tool result for backend unavailable.
fn backendUnavailableResult(allocator: std.mem.Allocator, backend_name: []const u8, operation: []const u8, configured_path: []const u8, status: []const u8, resolution: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "backend_error" });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "backend", .{ .string = backend_name });
    try obj.put(allocator, "operation", .{ .string = operation });
    try obj.put(allocator, "error", .{ .string = "Unavailable" });
    try obj.put(allocator, "error_kind", .{ .string = "unavailable" });
    try obj.put(allocator, "configured_path", .{ .string = configured_path });
    try obj.put(allocator, "status", .{ .string = status });
    try obj.put(allocator, "resolution", .{ .string = resolution });
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Returns a structured response for a session id revert has nothing to do
/// for: unknown to the server-side history, or already fully reverted.
fn sessionNotRevertible(allocator: std.mem.Allocator, session_id: []const u8, failure: editing.RevertFailure) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_patch_session_revert" });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "session_id", .{ .string = session_id });
    try obj.put(allocator, "applied", .{ .bool = false });
    try obj.put(allocator, "error_kind", .{ .string = switch (failure) {
        .not_found => "not_found",
        .already_reverted => "already_reverted",
    } });
    try obj.put(allocator, "history_truncated", .{ .bool = failure.historyTruncated() });
    try obj.put(allocator, "history_path", .{ .string = editing.history_path_default });
    try obj.put(allocator, "resolution", .{ .string = if (failure.historyTruncated()) switch (failure) {
        .not_found => "The server-side history has no apply recorded under this session_id, and it has dropped its oldest records to stay within its size bound, so the session may have been recorded before. Its preimage archives, if any, are left under " ++ editing.sessions_dir ++ "; restore the files manually or from version control.",
        .already_reverted => "Every apply still recorded under this session_id was already reverted or rolled back. The history has dropped its oldest records to stay within its size bound, so earlier applies of the session cannot be undone by this tool.",
    } else switch (failure) {
        .not_found => "The server-side history has no apply recorded under this session_id. Only sessions written by zigars_patch_session_apply apply=true in this workspace can be reverted.",
        .already_reverted => "Every apply recorded under this session_id was already reverted or rolled back; there is nothing left to undo.",
    } });
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Returns an allocator-owned JSON value for optional string.
fn optionalStringValue(allocator: std.mem.Allocator, value: ?[]const u8) !std.json.Value {
    if (value) |text| return ownedString(allocator, text);
    return .null;
}

/// Copies text into an allocator-owned JSON string value.
fn ownedString(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    return .{ .string = try allocator.dupe(u8, text) };
}

/// Copies a string slice into an allocator-owned JSON array.
fn stringArrayValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(try ownedString(allocator, value));
    return .{ .array = array };
}

/// Returns an allocator-owned JSON value for joined strings.
fn joinedStringsValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var out = std.ArrayList(u8).empty;
    for (values, 0..) |value, index| {
        if (index > 0) try out.append(allocator, ' ');
        try out.appendSlice(allocator, value);
    }
    return .{ .string = try out.toOwnedSlice(allocator) };
}

/// Returns an allocator-owned JSON value for next tool.
fn nextToolValue(allocator: std.mem.Allocator, tool: []const u8, reason: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "tool", try ownedString(allocator, tool));
    try obj.put(allocator, "reason", try ownedString(allocator, reason));
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for path failure name.
fn pathFailureNameValue(allocator: std.mem.Allocator, path: []const u8, error_name: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "file", try ownedString(allocator, path));
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "error", try ownedString(allocator, error_name));
    return .{ .object = obj };
}

/// Reads a string field from a JSON object when it has the expected type.
fn stringField(obj: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    return switch (obj.get(field) orelse .null) {
        .string => |s| s,
        else => null,
    };
}

/// Reads a boolean field from a JSON object when it has the expected type.
fn boolField(obj: std.json.ObjectMap, field: []const u8) ?bool {
    return switch (obj.get(field) orelse .null) {
        .bool => |b| b,
        else => null,
    };
}

/// Reads an integer field from a JSON object when it has the expected type.
fn integerField(obj: std.json.ObjectMap, field: []const u8) ?i64 {
    return switch (obj.get(field) orelse .null) {
        .integer => |i| i,
        else => null,
    };
}

/// Reads a string argument when it is present with the expected type.
fn argString(args: ?std.json.Value, name: []const u8) ?[]const u8 {
    const obj = switch (args orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return stringField(obj, name);
}

/// Reports whether an argument was passed at all, whatever its type.
fn argPresent(args: ?std.json.Value, name: []const u8) bool {
    const obj = switch (args orelse return false) {
        .object => |o| o,
        else => return false,
    };
    return obj.get(name) != null;
}

/// Reads a bool argument when it is present with the expected type.
fn argBool(args: ?std.json.Value, name: []const u8, default: bool) bool {
    return argBoolOptional(args, name) orelse default;
}

/// Reads a bool optional argument when it is present with the expected type.
fn argBoolOptional(args: ?std.json.Value, name: []const u8) ?bool {
    const obj = switch (args orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return boolField(obj, name);
}

/// Reads an int argument when it is present with the expected type.
fn argInt(args: ?std.json.Value, name: []const u8, default: i64) i64 {
    return argIntOptional(args, name) orelse default;
}

/// Reads an optional int argument when it is present with the expected type.
fn argIntOptional(args: ?std.json.Value, name: []const u8) ?i64 {
    const obj = switch (args orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return integerField(obj, name);
}

/// Clamps requested timeout to the supported command timeout range.
fn timeoutMs(context: app_context.Context, args: ?std.json.Value) i64 {
    return command_timeouts.clampPerCall(argInt(args, "timeout_ms", context.timeouts.command_ms));
}

/// Returns the SHA-256 digest as lowercase hexadecimal text.
fn sha256Hex(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

const fakes = @import("../../../testing/fakes/root.zig");

test "transactional editing adapter covers create validate revert and code action flows" {
    const allocator = std.testing.allocator;
    var commands = fakes.FakeCommandRunner.init(allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();
    const context = transactionalTestContext(&commands, &workspace, &clock);

    try workspace.expectResolve(.{ .path = "src/main.zig", .for_output = true, .provenance = "patch_session_resolve" }, "/repo/src/main.zig");
    try workspace.expectResolve(.{ .path = "src/denied.zig", .for_output = true, .provenance = "patch_session_resolve" }, "/repo/src/denied.zig");
    try workspace.expectRead(.{
        .path = "src/main.zig",
        .max_bytes = editing.max_session_file_bytes,
        .provenance = "patch_session_snapshot",
    }, "const value = 1;\n");
    try workspace.expectReadError(.{
        .path = "src/denied.zig",
        .max_bytes = editing.max_session_file_bytes,
        .provenance = "patch_session_snapshot",
    }, error.AccessDenied);
    var create_args = std.json.ObjectMap.empty;
    defer create_args.deinit(allocator);
    try create_args.put(allocator, "files", .{ .string = "src/main.zig src/denied.zig" });
    try create_args.put(allocator, "goal", .{ .string = "cover mixed session creation" });
    const created = try zigarsPatchSessionCreate(allocator, context, .{ .object = create_args });
    defer mcp_result.deinitToolResult(allocator, created);
    try std.testing.expect(!created.structuredContent.?.object.get("safe_to_edit").?.bool);

    // Revert looks the session up in the server-side history only.
    try workspace.expectReadError(.{
        .path = editing.history_path_default,
        .max_bytes = editing.history_max_bytes,
        .provenance = "patch_session_history_read",
    }, error.FileNotFound);
    var revert_args = std.json.ObjectMap.empty;
    defer revert_args.deinit(allocator);
    try revert_args.put(allocator, "session_id", .{ .string = "missing-session" });
    const missing_revert = try zigarsPatchSessionRevert(allocator, context, .{ .object = revert_args });
    defer mcp_result.deinitToolResult(allocator, missing_revert);
    try std.testing.expectEqualStrings("not_found", missing_revert.structuredContent.?.object.get("error_kind").?.string);
    try std.testing.expect(!missing_revert.structuredContent.?.object.get("history_truncated").?.bool);

    try clock.pushInstant(.{ .unix_ms = 1_700_000_010_000, .monotonic_ms = 1 });
    try workspace.expectReadError(.{
        .path = "validation.jsonl",
        .max_bytes = validation_workflows.history_max_bytes,
        .provenance = "zigars_validation_run history preimage",
    }, error.FileNotFound);
    var validate_args = std.json.ObjectMap.empty;
    defer validate_args.deinit(allocator);
    try validate_args.put(allocator, "mode", .{ .string = "quick" });
    try validate_args.put(allocator, "changed_files", .{ .string = "notes.txt" });
    try validate_args.put(allocator, "output", .{ .string = "validation.jsonl" });
    try validate_args.put(allocator, "apply", .{ .bool = true });
    const validation_failed = try zigarsPatchSessionValidate(allocator, context, .{ .object = validate_args });
    defer mcp_result.deinitToolResult(allocator, validation_failed);
    try std.testing.expectEqualStrings("tool_error", validation_failed.structuredContent.?.object.get("kind").?.string);
    try std.testing.expectEqual(@as(usize, 1), workspace.writeCalls().len);

    try workspace.verify();
    try commands.verify();
    try clock.verify();
}

test "transactional editing adapter helper parsers and errors are explicit" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const parsed = try std.json.parseFromSlice(std.json.Value, scratch,
        \\{"files":[{"path":"src/a.zig","content":"a"},{"file":"src/b.zig","content":"b"}]}
    , .{});
    var replacements = std.ArrayList(editing.Replacement).empty;
    defer replacements.deinit(scratch);
    try collectReplacements(scratch, &replacements, parsed.value);
    try std.testing.expectEqual(@as(usize, 2), replacements.items.len);

    const bad_files = try std.json.parseFromSlice(std.json.Value, scratch, "{\"files\":123}", .{});
    try std.testing.expectError(error.InvalidArguments, collectReplacements(scratch, &replacements, bad_files.value));
    const bad_item = try std.json.parseFromSlice(std.json.Value, scratch, "[123]", .{});
    try std.testing.expectError(error.InvalidArguments, collectReplacements(scratch, &replacements, bad_item.value));

    var validation_args_source = std.json.ObjectMap.empty;
    defer validation_args_source.deinit(allocator);
    try validation_args_source.put(allocator, "edits", .{ .string = "[{\"file\":\"src/a.zig\",\"content\":\"a\"},{\"path\":\"src/b.zig\",\"content\":\"b\"}]" });
    const validation_args = try validationArgsFromSessionArgs(scratch, .{ .object = validation_args_source });
    try std.testing.expectEqualStrings("src/a.zig src/b.zig", validation_args.object.get("changed_files").?.string);

    var commands = fakes.FakeCommandRunner.init(allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();
    // Each path is classified by what it resolves to inside the workspace.
    try workspace.expectResolve(.{ .path = "src/old.zig", .for_output = true, .provenance = "editing.edit_policy_check" }, "/repo/src/old.zig");
    try workspace.expectResolve(.{ .path = "src/new.zig", .for_output = true, .provenance = "editing.edit_policy_check" }, "/repo/vendor/new.zig");
    var policy_args = std.json.ObjectMap.empty;
    defer policy_args.deinit(allocator);
    try policy_args.put(allocator, "patch", .{ .string = "--- a/src/old.zig\n+++ b/src/new.zig\n" });
    const policy = try zigarsEditPolicyCheck(allocator, transactionalTestContext(&commands, &workspace, &clock), .{ .object = policy_args });
    defer mcp_result.deinitToolResult(allocator, policy);
    const checked = policy.structuredContent.?.object.get("checked").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), checked.len);
    try std.testing.expectEqualStrings("vendor/new.zig", checked[1].object.get("canonical_path").?.string);
    try std.testing.expect(!policy.structuredContent.?.object.get("allow_direct_edit").?.bool);
    try workspace.verify();

    try std.testing.expectError(error.OutOfMemory, transactionalError(allocator, "zig_update_imports", "parse", error.OutOfMemory));
    const invalid = try transactionalError(allocator, "zig_update_imports", "parse", error.InvalidArguments);
    defer mcp_result.deinitToolResult(allocator, invalid);
    try std.testing.expectEqualStrings("argument_error", invalid.structuredContent.?.object.get("kind").?.string);
    const outside = try transactionalError(allocator, "zig_update_imports", "read", error.PathOutsideWorkspace);
    defer mcp_result.deinitToolResult(allocator, outside);
    try std.testing.expectEqualStrings("workspace_path_error", outside.structuredContent.?.object.get("kind").?.string);
    const generic = try transactionalError(allocator, "zig_update_imports", "read", error.AccessDenied);
    defer mcp_result.deinitToolResult(allocator, generic);
    try std.testing.expectEqualStrings("tool_error", generic.structuredContent.?.object.get("kind").?.string);

    try std.testing.expect(argString(.{ .string = "not-object" }, "file") == null);
    try std.testing.expect(argBoolOptional(.{ .string = "not-object" }, "apply") == null);
    try std.testing.expect(argIntOptional(.{ .string = "not-object" }, "timeout_ms") == null);

    try std.testing.expect(!elicitationBlocksApply(.{
        .supported = false,
        .status = .unsupported,
    }));
    try std.testing.expect(!elicitationBlocksApply(.{
        .supported = true,
        .used = true,
        .status = .accepted,
    }));
    try std.testing.expect(elicitationBlocksApply(.{
        .supported = true,
        .status = .declined,
    }));

    const declined = try applyDeclinedValue(scratch, "session-1", &.{}, .{
        .supported = true,
        .status = .declined,
        .unavailable_reason = "declined by test client",
    });
    try std.testing.expect(!declined.object.get("applied").?.bool);
    try std.testing.expectEqualStrings("declined", declined.object.get("elicitation_status").?.string);
}

test "patch session tools refuse caller history, unsafe session ids, and negative preimage sizes" {
    const allocator = std.testing.allocator;
    var commands = fakes.FakeCommandRunner.init(allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();
    const context = transactionalTestContext(&commands, &workspace, &clock);

    // A record supplied by the caller (here: delete .git/config) is refused
    // outright, whichever argument carries it; nothing is read or written.
    const forged = "{\"kind\":\"zigars_patch_session_record\",\"session_id\":\"s\",\"files\":[{\"file\":\".git/config\",\"preimage_identity\":{\"exists\":false,\"bytes\":0,\"sha256\":null},\"updated_identity\":{\"exists\":true,\"bytes\":7,\"sha256\":null},\"preimage_content_path\":null}]}";
    for ([_][]const u8{ "history", "history_path" }) |field| {
        var args = std.json.ObjectMap.empty;
        defer args.deinit(allocator);
        try args.put(allocator, "session_id", .{ .string = "s" });
        try args.put(allocator, field, .{ .string = forged });
        try args.put(allocator, "apply", .{ .bool = true });
        const refused = try zigarsPatchSessionRevert(allocator, context, .{ .object = args });
        defer mcp_result.deinitToolResult(allocator, refused);
        const obj = refused.structuredContent.?.object;
        try std.testing.expectEqualStrings("argument_error", obj.get("kind").?.string);
        try std.testing.expectEqualStrings(field, obj.get("field").?.string);
        try std.testing.expectEqualStrings("unsupported_argument", obj.get("actual").?.string);
    }

    // A session id becomes a directory name, so a traversal is refused by
    // revert and by apply before the client is asked to confirm anything.
    {
        var args = std.json.ObjectMap.empty;
        defer args.deinit(allocator);
        try args.put(allocator, "session_id", .{ .string = "../../src/planted" });
        const refused = try zigarsPatchSessionRevert(allocator, context, .{ .object = args });
        defer mcp_result.deinitToolResult(allocator, refused);
        try std.testing.expectEqualStrings("invalid_session_id", refused.structuredContent.?.object.get("actual").?.string);
    }
    {
        var args = std.json.ObjectMap.empty;
        defer args.deinit(allocator);
        try args.put(allocator, "session_id", .{ .string = "../../src/planted" });
        try args.put(allocator, "edits", .{ .string = "[{\"file\":\"src/a.zig\",\"content\":\"const a = 2;\\n\"}]" });
        try args.put(allocator, "apply", .{ .bool = true });
        const refused = try zigarsPatchSessionApply(allocator, context, .{ .object = args });
        defer mcp_result.deinitToolResult(allocator, refused);
        try std.testing.expectEqualStrings("invalid_session_id", refused.structuredContent.?.object.get("actual").?.string);
    }

    // A negative byte count is an argument error, not a crash; no apply needed.
    {
        var args = std.json.ObjectMap.empty;
        defer args.deinit(allocator);
        try args.put(allocator, "edits", .{ .string = "[{\"file\":\"src/a.zig\",\"content\":\"x\"}]" });
        try args.put(allocator, "expected_preimages", .{ .string = "[{\"file\":\"src/a.zig\",\"exists\":true,\"bytes\":-1,\"sha256\":\"00\"}]" });
        const refused = try zigarsPatchSessionPreview(allocator, context, .{ .object = args });
        defer mcp_result.deinitToolResult(allocator, refused);
        const obj = refused.structuredContent.?.object;
        try std.testing.expectEqualStrings("argument_error", obj.get("kind").?.string);
        try std.testing.expectEqualStrings("expected_preimages", obj.get("field").?.string);
    }
    try std.testing.expectEqual(@as(usize, 0), workspace.resolveCalls().len);
    try std.testing.expectEqual(@as(usize, 0), workspace.readCalls().len);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    try std.testing.expectError(error.InvalidArguments, parseExpectedPreimages(scratch, "[{\"file\":\"a\",\"exists\":true,\"bytes\":-1}]"));
    try std.testing.expectError(error.InvalidArguments, parseExpectedPreimages(scratch, "[{\"file\":\"a\",\"exists\":true,\"bytes\":-9223372036854775808}]"));
    try std.testing.expectError(error.InvalidArguments, parseExpectedPreimages(scratch, "not json"));
    const largest = try parseExpectedPreimages(scratch, "[{\"file\":\"a\",\"exists\":true,\"bytes\":9223372036854775807}]");
    try std.testing.expectEqual(@as(usize, std.math.maxInt(i64)), largest[0].identity.bytes);

    // Line numbers from the client go through a checked conversion too.
    try std.testing.expect(lineNumber(0) == null);
    try std.testing.expect(lineNumber(-1) == null);
    try std.testing.expect(lineNumber(std.math.minInt(i64)) == null);
    try std.testing.expectEqual(@as(usize, 3), lineNumber(3).?);
}

test "apply elicitation params keep vendor fields under _meta and use form mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const params = (try applyElicitationParams(scratch, "patch-abc", 3)).object;
    try std.testing.expectEqualStrings("form", params.get("mode").?.string);
    try std.testing.expectEqualStrings("Apply zigars patch session patch-abc to 3 workspace source files?", params.get("message").?.string);
    // Only fields from the MCP ElicitRequestFormParams schema sit at the top level.
    for (params.keys()) |key| {
        const allowed = [_][]const u8{ "mode", "message", "requestedSchema", "_meta" };
        var known = false;
        for (allowed) |name| known = known or std.mem.eql(u8, key, name);
        try std.testing.expect(known);
    }
    const session = params.get("_meta").?.object.get(patch_session_meta_key).?.object;
    try std.testing.expectEqualStrings("patch-abc", session.get("session_id").?.string);
    try std.testing.expectEqual(@as(i64, 3), session.get("changed_file_count").?.integer);
    try std.testing.expectEqualStrings("confirm", params.get("requestedSchema").?.object.get("required").?.array.items[0].string);

    const single = (try applyElicitationParams(scratch, "patch-one", 1)).object;
    try std.testing.expectEqualStrings("Apply zigars patch session patch-one to 1 workspace source file?", single.get("message").?.string);
}

test "apply confirmation binding changes with every bound argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const replacements = [_]editing.Replacement{.{ .file = "src/main.zig", .content = "const x = 3;\n" }};
    const expected = [_]editing.ExpectedPreimage{.{ .file = "src/main.zig", .identity = .{ .exists = true, .bytes = 13, .sha256 = "abc" } }};
    const base = try applyConfirmationBinding(scratch, "session-1", &replacements, &expected);
    try std.testing.expectEqualStrings(base, try applyConfirmationBinding(scratch, "session-1", &replacements, &expected));

    const other_content = [_]editing.Replacement{.{ .file = "src/main.zig", .content = "const x = 4;\n" }};
    const other_file = [_]editing.Replacement{.{ .file = "src/other.zig", .content = "const x = 3;\n" }};
    const other_preimage = [_]editing.ExpectedPreimage{.{ .file = "src/main.zig", .identity = .{ .exists = true, .bytes = 13, .sha256 = "abd" } }};
    const variants = [_][]const u8{
        try applyConfirmationBinding(scratch, "session-2", &replacements, &expected),
        try applyConfirmationBinding(scratch, "session-1", &other_content, &expected),
        try applyConfirmationBinding(scratch, "session-1", &other_file, &expected),
        try applyConfirmationBinding(scratch, "session-1", &replacements, &other_preimage),
        try applyConfirmationBinding(scratch, "session-1", &replacements, &.{}),
    };
    for (variants) |variant| try std.testing.expect(!std.mem.eql(u8, base, variant));
    try std.testing.expectEqualStrings("input_required", protocolStatusName(.input_required));
}

test "patch session revert reports a truncated history and goals over the cap are argument errors" {
    const allocator = std.testing.allocator;
    var commands = fakes.FakeCommandRunner.init(allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();
    const context = transactionalTestContext(&commands, &workspace, &clock);

    // The history dropped its oldest lines: an unknown session may have been
    // among them, and the refusal says so.
    try workspace.expectRead(.{
        .path = editing.history_path_default,
        .max_bytes = editing.history_max_bytes,
        .provenance = "patch_session_history_read",
    }, "{\"kind\":\"zigars_patch_session_history_truncated\",\"schema_version\":1,\"recorded_unix_ms\":1}\n");
    {
        var args = std.json.ObjectMap.empty;
        defer args.deinit(allocator);
        try args.put(allocator, "session_id", .{ .string = "evicted" });
        const refused = try zigarsPatchSessionRevert(allocator, context, .{ .object = args });
        defer mcp_result.deinitToolResult(allocator, refused);
        const obj = refused.structuredContent.?.object;
        try std.testing.expectEqualStrings("not_found", obj.get("error_kind").?.string);
        try std.testing.expect(obj.get("history_truncated").?.bool);
        try std.testing.expect(std.mem.indexOf(u8, obj.get("resolution").?.string, "size bound") != null);
    }

    // A goal over the cap is refused before anything is read.
    const long_goal: [editing.max_goal_len + 1]u8 = @splat('g');
    for ([_]bool{ false, true }) |apply| {
        var args = std.json.ObjectMap.empty;
        defer args.deinit(allocator);
        try args.put(allocator, "session_id", .{ .string = "goal-cap" });
        try args.put(allocator, "goal", .{ .string = &long_goal });
        try args.put(allocator, "edits", .{ .string = "[{\"file\":\"src/a.zig\",\"content\":\"const a = 2;\\n\"}]" });
        if (apply) try args.put(allocator, "apply", .{ .bool = true });
        const refused = if (apply) try zigarsPatchSessionApply(allocator, context, .{ .object = args }) else try zigarsPatchSessionPreview(allocator, context, .{ .object = args });
        defer mcp_result.deinitToolResult(allocator, refused);
        const obj = refused.structuredContent.?.object;
        try std.testing.expectEqualStrings("argument_error", obj.get("kind").?.string);
        try std.testing.expectEqualStrings("goal", obj.get("field").?.string);
        try std.testing.expectEqualStrings("too_long", obj.get("actual").?.string);
    }
    try std.testing.expectEqual(@as(usize, 0), workspace.resolveCalls().len);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
}

test "zig_extract_decl publishes the one-based line range its handler enforces" {
    const allocator = std.testing.allocator;
    const manifest = @import("../../../manifest/mod.zig");
    const spec = manifest.find("zig_extract_decl").?.input_schema;
    // The published minimum is the smallest line the handler accepts, and the
    // wording says so; the zero-based default hint of LSP tools is not used.
    for (spec.fields) |field| {
        if (!std.mem.eql(u8, field[0], "start_line") and !std.mem.eql(u8, field[0], "end_line")) continue;
        const hint = manifest.tooling.hintFor(spec, field);
        try std.testing.expectEqual(@as(?i64, 1), hint.minimum);
        try std.testing.expect(std.mem.startsWith(u8, hint.description, "One-based"));
        try std.testing.expect(std.mem.indexOf(u8, hint.description, "Zero-based") == null);
    }
    // The LSP tools keep their zero-based positions.
    const lsp_hint = manifest.tooling.hintFor(manifest.find("zig_hover").?.input_schema, .{ "line", "integer", true });
    try std.testing.expectEqual(@as(?i64, 0), lsp_hint.minimum);

    var commands = fakes.FakeCommandRunner.init(allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();
    const context = transactionalTestContext(&commands, &workspace, &clock);

    // One below the published minimum is an argument error; the minimum
    // itself names the first line of the file.
    const minimum = manifest.tooling.hintFor(spec, .{ "start_line", "integer", true }).minimum.?;
    for ([_]i64{ minimum - 1, minimum }) |line| {
        var args = std.json.ObjectMap.empty;
        defer args.deinit(allocator);
        try args.put(allocator, "file", .{ .string = "src/a.zig" });
        try args.put(allocator, "target_file", .{ .string = "src/b.zig" });
        try args.put(allocator, "start_line", .{ .integer = line });
        try args.put(allocator, "end_line", .{ .integer = line });
        if (line == minimum) {
            try workspace.expectResolve(.{ .path = "src/a.zig", .for_output = true, .provenance = "editing_workflow_resolve" }, "/repo/src/a.zig");
            try workspace.expectResolve(.{ .path = "src/b.zig", .for_output = true, .provenance = "editing_workflow_resolve" }, "/repo/src/b.zig");
            try workspace.expectRead(.{ .path = "src/a.zig", .max_bytes = editing.max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, "const one = 1;\nconst two = 2;\n");
            try workspace.expectReadError(.{ .path = "src/b.zig", .max_bytes = editing.max_session_file_bytes, .provenance = "editing_workflow_snapshot" }, error.FileNotFound);
        }
        const result = try zigExtractDecl(allocator, context, .{ .object = args });
        defer mcp_result.deinitToolResult(allocator, result);
        const obj = result.structuredContent.?.object;
        if (line < minimum) {
            try std.testing.expectEqualStrings("argument_error", obj.get("kind").?.string);
        } else {
            try std.testing.expectEqualStrings("zig_extract_decl", obj.get("kind").?.string);
            const target_diff = obj.get("files").?.array.items[1].object.get("diff").?.string;
            try std.testing.expect(std.mem.indexOf(u8, target_diff, "+const one = 1;") != null);
            try std.testing.expect(std.mem.indexOf(u8, target_diff, "two") == null);
        }
    }
    try workspace.verify();
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
}

/// Creates transactional test context from the ports required by the adapter.
fn transactionalTestContext(
    command_runner: *fakes.FakeCommandRunner,
    workspace_store: *fakes.FakeWorkspaceStore,
    clock_and_ids: *fakes.FakeClockAndIds,
) app_context.Context {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
        .tool_paths = .{ .zig = "zig" },
        .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
        .zls_state = .{},
        .ports = .{
            .command_runner = command_runner.port(),
            .workspace = workspace_store.port(),
            .clock_and_ids = clock_and_ids.port(),
        },
    };
}
