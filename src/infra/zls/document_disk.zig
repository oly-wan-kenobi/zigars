//! Reads the on-disk text of a ZLS document through the workspace sandbox.
//!
//! Every read goes through `Workspace.readResolvedAlloc`: the file is opened
//! relative to its canonical parent inside the workspace root, without
//! following a final-component symlink and without blocking, and only a
//! regular file is read. A FIFO, socket, device, or directory named `*.zig`
//! therefore fails the call at once instead of parking it (and, under the
//! runtime lock, every later call) in `open`.
const std = @import("std");
const Workspace = @import("../workspace/workspace.zig").Workspace;

/// Ways a document read fails, as the document layer reports them.
pub const ReadError = error{
    FileNotFound,
    /// Over the per-document byte limit.
    DocumentTooLarge,
    /// A directory, FIFO, socket, or device rather than a regular file.
    NotRegularFile,
    AccessDenied,
    PermissionDenied,
    /// The path left the workspace root, or its final component is a symlink.
    PathOutsideWorkspace,
    OutOfMemory,
    /// Any other read failure.
    FileReadError,
};

/// Reads `path`, a canonical absolute path inside `workspace_root` (as the
/// workspace resolver returns it), into `allocator`-owned memory of at most
/// `max_bytes` bytes. `workspace_root` must be the canonical root the session's
/// `Workspace` was built from; only the containment check uses it.
pub fn read(io: std.Io, allocator: std.mem.Allocator, workspace_root: []const u8, path: []const u8, max_bytes: usize) ReadError![]u8 {
    // `readResolvedAlloc` uses only the root of the workspace it is called on.
    const workspace: Workspace = .{ .allocator = allocator, .io = io, .root = workspace_root, .cache_root = workspace_root };
    return workspace.readResolvedAlloc(io, allocator, path, max_bytes) catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => error.FileNotFound,
        error.StreamTooLong => error.DocumentTooLarge,
        error.IsDir, error.NotRegularFile => error.NotRegularFile,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.PathOutsideWorkspace, error.SymLinkLoop => error.PathOutsideWorkspace,
        error.OutOfMemory => error.OutOfMemory,
        else => error.FileReadError,
    };
}
