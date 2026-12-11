//! Replays the tracked documents into a freshly started ZLS session.
//!
//! After the replay, what DocumentState tracks matches what the new ZLS
//! holds, so the clean-document re-sync in `ensureOpen` stays correct across
//! a restart:
//! - A replayed document records the hash of the text that was sent. For a
//!   clean document that is the file as it is now, which may differ from the
//!   text the previous ZLS had; if the file later returns to that older text,
//!   the next sync sends it.
//! - A document whose replay failed for its own reasons (its file is gone or
//!   unreadable, or its URI does not decode) is no longer tracked: the new
//!   ZLS never opened it, so the next sync sends a fresh didOpen instead of a
//!   didChange for a document ZLS does not know, or a wait for diagnostics
//!   that never come. Its unsaved text, if any, is dropped with it.
//! - When the send fails because the client itself stopped (ZLS exited or
//!   stopped reading), every document stays tracked: the next session start
//!   replays them all again.
//!
//! The document state is taken as `anytype` (always `*DocumentState` from
//! documents.zig) so this module does not import documents.zig, which
//! imports it: the architecture guard forbids the import cycle.
const std = @import("std");
const LspClient = @import("client.zig").LspClient;
const lsp_types = @import("types.zig");
const retained = @import("document_retained.zig");
const uri_util = @import("uri.zig");

/// One tracked document as it was when the replay started.
const ReplayDoc = struct {
    uri: []u8,
    version: i64,
    /// Retained unsaved text; null for a clean document.
    content: ?[]u8,
};

/// `DocumentState.ReopenSummary`, named through the state pointer's type.
fn ReopenSummaryOf(comptime StatePtr: type) type {
    return @FieldType(std.meta.Child(StatePtr), "last_reopen");
}

/// Implements `DocumentState.reopenAll` for `state: *DocumentState`.
/// Best-effort: individual failures increment the failed counter without
/// aborting the others.
pub fn reopenAll(state: anytype, lsp_client: *LspClient) ReopenSummaryOf(@TypeOf(state)) {
    var summary: ReopenSummaryOf(@TypeOf(state)) = .{};
    var docs: std.ArrayList(ReplayDoc) = .empty;
    defer {
        for (docs.items) |doc| {
            state.allocator.free(doc.uri);
            if (doc.content) |content| state.allocator.free(content);
        }
        docs.deinit(state.allocator);
    }
    snapshot(state, &docs, &summary);

    for (docs.items) |doc| {
        summary.attempted += 1;
        if (replay(state, lsp_client, doc)) |sent_hash| {
            recordReplayed(state, doc, sent_hash);
            summary.succeeded += 1;
        } else |err| {
            summary.failed += 1;
            // A client that stopped is not this document's fault: keep it for
            // the replay of the next session.
            if (err != error.SendFailed or lsp_client.isRunning()) untrack(state, doc);
        }
    }
    state.mutex.lock();
    state.last_reopen = summary;
    state.mutex.unlock();
    return summary;
}

/// Copies every tracked document under the lock, so the sends below run
/// without it. A document that cannot be copied is counted as skipped.
fn snapshot(state: anytype, docs: *std.ArrayList(ReplayDoc), summary: *ReopenSummaryOf(@TypeOf(state))) void {
    state.mutex.lock();
    defer state.mutex.unlock();
    var it = state.open_docs.iterator();
    while (it.next()) |entry| {
        const uri = state.allocator.dupe(u8, entry.key_ptr.*) catch {
            summary.skipped += 1;
            continue;
        };
        const content = if (entry.value_ptr.content) |stored|
            state.allocator.dupe(u8, stored) catch {
                state.allocator.free(uri);
                summary.skipped += 1;
                continue;
            }
        else
            null;
        docs.append(state.allocator, .{ .uri = uri, .version = entry.value_ptr.version, .content = content }) catch {
            state.allocator.free(uri);
            if (content) |bytes| state.allocator.free(bytes);
            summary.skipped += 1;
            continue;
        };
    }
}

/// Why one document's replay failed.
const ReplayError = error{
    /// Its URI did not decode to a path (or memory ran out doing so).
    DecodeFailed,
    /// Its file could not be read.
    ReadFailed,
    /// didOpen could not be sent.
    SendFailed,
};

/// Sends didOpen for `doc` with its retained unsaved text, or its file's
/// current text, at its tracked version, and returns the hash of the text sent.
fn replay(state: anytype, lsp_client: *LspClient, doc: ReplayDoc) ReplayError!u64 {
    const path = uri_util.uriToPath(state.allocator, doc.uri) catch {
        state.logger.warn("docs", "failed to decode {s} for reopen", .{doc.uri});
        return error.DecodeFailed;
    };
    defer state.allocator.free(path);

    var disk_content: ?[]u8 = null;
    defer if (disk_content) |content| state.allocator.free(content);
    const content = doc.content orelse blk: {
        disk_content = state.readDiskDocument(path) catch |err| {
            state.logger.warn("docs", "failed to re-read {s} for reopen: {}", .{ path, err });
            return error.ReadFailed;
        };
        break :blk disk_content.?;
    };

    var arena = std.heap.ArenaAllocator.init(state.allocator);
    defer arena.deinit();
    lsp_client.sendNotification(arena.allocator(), "textDocument/didOpen", lsp_types.DidOpenTextDocumentParams{
        .textDocument = .{ .uri = doc.uri, .languageId = "zig", .version = doc.version, .text = content },
    }) catch |err| {
        state.logger.warn("docs", "failed to reopen {s}: {}", .{ path, err });
        return error.SendFailed;
    };
    return std.hash.Wyhash.hash(0, content);
}

/// Records the hash of the text the new ZLS was sent for `doc`, unless the
/// document changed or was closed meanwhile.
fn recordReplayed(state: anytype, doc: ReplayDoc, sent_hash: u64) void {
    state.mutex.lock();
    defer state.mutex.unlock();
    const info = state.open_docs.getPtr(doc.uri) orelse return;
    if (info.version == doc.version) info.content_hash = sent_hash;
}

/// Stops tracking `doc` (the new ZLS never opened it), unless it changed or
/// was closed meanwhile. Frees its key and any retained unsaved text.
fn untrack(state: anytype, doc: ReplayDoc) void {
    state.mutex.lock();
    defer state.mutex.unlock();
    const info = state.open_docs.get(doc.uri) orelse return;
    if (info.version != doc.version) return;
    const removed = state.open_docs.fetchRemove(doc.uri) orelse return;
    retained.subtractRetainedBytesLocked(&state.retained_content_bytes, retained.contentLen(removed.value.content));
    state.allocator.free(removed.key);
    if (removed.value.content) |content| state.allocator.free(content);
}
