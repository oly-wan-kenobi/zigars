//! Adapts workspace-relative file operations to the WorkspaceStore port.
//! Every path is resolved through the Workspace sandbox before access;
//! callers may not bypass containment by supplying absolute or escaping paths.
const std = @import("std");

const ports = @import("../../app/ports.zig");
const command = @import("../process/command.zig");
const workspace_mod = @import("workspace.zig");

/// Selects whether reads resolve against existing input paths or output paths.
pub const ReadResolution = enum {
    input,
    output,
};

/// WorkspaceStore port backed by real filesystem calls under a Workspace root.
pub const Store = struct {
    workspace: *workspace_mod.Workspace,
    io: std.Io,
    default_read_limit: usize = command.output_limit,
    read_resolution: ReadResolution = .input,
    cancellation_token: ?ports.CancellationToken = null,

    const Self = @This();

    /// Stores borrowed workspace pointer and default read options.
    pub fn init(workspace: *workspace_mod.Workspace, io: std.Io, options: Options) Self {
        // Capture all required dependencies up front so later calls can stay predictable.
        return .{
            .workspace = workspace,
            .io = io,
            .default_read_limit = options.default_read_limit,
            .read_resolution = options.read_resolution,
            .cancellation_token = options.cancellation_token,
        };
    }

    /// Configuration for filesystem-backed workspace reads.
    pub const Options = struct {
        default_read_limit: usize = command.output_limit,
        read_resolution: ReadResolution = .input,
        cancellation_token: ?ports.CancellationToken = null,
    };

    /// Exposes this store through the WorkspaceStore vtable.
    pub fn port(self: *Self) ports.WorkspaceStore {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .resolve = resolve,
                .read = read,
                .write = write,
                .delete = delete,
                .exists = exists,
                .ensure_dir = ensureDir,
                .scan_directory = scanDirectory,
                .write_committed = writeCommitted,
                .delete_committed = deleteCommitted,
                .check_cancelled = checkCancelled,
            },
        };
    }

    /// Resolves an input path; returned memory belongs to the workspace allocator.
    pub fn resolveInputPath(self: *Self, path: []const u8) ![]const u8 {
        return self.workspace.resolve(path);
    }

    /// Resolves an output path; returned memory belongs to the workspace allocator.
    pub fn resolveOutputPath(self: *Self, path: []const u8) ![]const u8 {
        return self.workspace.resolveOutput(path);
    }

    /// Frees a path returned by resolveInputPath or resolveOutputPath.
    pub fn freeResolvedPath(self: *Self, path: []const u8) void {
        self.workspace.allocator.free(path);
    }

    /// Resolves a workspace path through the sandbox and returns an allocator-owned copy.
    /// Fails with PathOutsideWorkspace if the path escapes the workspace root.
    fn resolve(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceResolveRequest) ports.PortError!ports.WorkspaceResolveResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *Self = @ptrCast(@alignCast(ptr));
        const resolved = if (request.for_output)
            self.workspace.resolveOutput(request.path) catch |err| return mapPortError(err)
        else
            self.workspace.resolve(request.path) catch |err| return mapPortError(err);
        defer self.workspace.allocator.free(resolved);
        return .{ .path = allocator.dupe(u8, resolved) catch return error.OutOfMemory, .owns_path = true };
    }

    /// Reads stored data through this port implementation.
    fn read(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const use_output = request.for_output orelse (self.read_resolution == .output);
        // An entry-only read names the entry itself, so a final symlink is
        // left unresolved and the no-follow open below refuses it.
        const resolved = if (request.entry_only)
            self.workspace.resolveEntry(request.path) catch |err| return mapPortError(err)
        else if (use_output)
            self.workspace.resolveOutput(request.path) catch |err| return mapPortError(err)
        else
            self.workspace.resolve(request.path) catch |err| return mapPortError(err);
        defer self.workspace.allocator.free(resolved);
        const max_bytes = request.max_bytes orelse self.default_read_limit;
        // Every open goes through the contained parent handle without
        // following a final-component symlink, so a file swapped for an
        // outside-pointing symlink after `resolve` is never read.
        if (max_bytes == 0) {
            // max_bytes == 0 means the caller wants an existence/openability check
            // without reading any bytes; open and immediately close, return empty.
            // A directory is there too, as far as that check goes.
            var file = self.workspace.openResolvedFile(self.io, resolved) catch |err| switch (err) {
                error.IsDir => return .{ .bytes = "" },
                else => return mapPortError(err),
            };
            file.close(self.io);
            return .{ .bytes = "" };
        }
        const bytes = self.workspace.readResolvedAlloc(self.io, allocator, resolved, max_bytes) catch |err| return mapPortError(err);
        return .{ .bytes = bytes, .owns_bytes = true };
    }

    /// Writes bytes through this port implementation. An `.artifact` write
    /// (the default) is refused with ProtectedSourcePath when its canonical
    /// target is protected source; only `.source_mutation` writes, which
    /// usecases issue after their apply gate, may write source files.
    fn write(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.isCancelled()) return error.Cancelled;
        return writeCommitted(ptr, request);
    }

    /// `write` without the cancellation check: the port's `writeCommitted`,
    /// for a source-write critical section that has already begun.
    fn writeCommitted(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *Self = @ptrCast(@alignCast(ptr));
        const options: workspace_mod.WriteOptions = .{ .owner_only = request.owner_only };
        const written = switch (request.intent) {
            .artifact => if (request.entry_only)
                self.writeArtifactEntry(request.path, request.bytes, options)
            else
                self.workspace.writeArtifactFileWith(self.io, request.path, request.bytes, options),
            .source_mutation => self.workspace.writeFileOutcome(self.io, request.path, request.bytes),
        };
        const outcome = written catch |err| return mapPortError(err);
        return .{
            .bytes_written = request.bytes.len,
            .replaced_existing = outcome.replaced_existing,
        };
    }

    /// An entry-only artifact write: the entry at `path` is resolved without
    /// following it, so the closing rename replaces a symlink planted there
    /// instead of writing to its target.
    fn writeArtifactEntry(self: *Self, path: []const u8, bytes: []const u8, options: workspace_mod.WriteOptions) !workspace_mod.WriteOutcome {
        const resolved = try self.workspace.resolveArtifactEntry(path);
        defer self.workspace.allocator.free(resolved);
        return self.workspace.writeResolvedArtifactWith(self.io, resolved, bytes, options);
    }

    /// Deletes a path through this port implementation.
    fn delete(ptr: *anyopaque, request: ports.WorkspaceDeleteRequest) ports.PortError!ports.WorkspaceDeleteResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.isCancelled()) return error.Cancelled;
        return deleteCommitted(ptr, request);
    }

    /// `delete` without the cancellation check: the port's `deleteCommitted`.
    fn deleteCommitted(ptr: *anyopaque, request: ports.WorkspaceDeleteRequest) ports.PortError!ports.WorkspaceDeleteResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        // The entry itself, not where a symlink there points: a link is
        // removed, and its target is left alone.
        const resolved = self.workspace.resolveEntry(request.path) catch |err| return mapPortError(err);
        defer self.workspace.allocator.free(resolved);
        self.workspace.deleteResolvedFile(self.io, resolved) catch |err| switch (err) {
            error.FileNotFound => {
                if (!request.missing_ok) return error.FileNotFound;
                return .{ .deleted = false };
            },
            else => return mapPortError(err),
        };
        return .{ .deleted = true };
    }

    /// Checks path existence through this port implementation. A directory
    /// reports `entry_count`, the number of its direct children; nothing below
    /// them is visited. An entry that is neither a directory nor a regular
    /// file (a FIFO, socket, or device) exists with no `kind`.
    fn exists(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceExistsRequest) ports.PortError!ports.WorkspaceExistsResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const resolved = if (request.for_output)
            self.workspace.resolveOutput(request.path) catch |err| return existsResolveError(err)
        else
            self.workspace.resolve(request.path) catch |err| return existsResolveError(err);
        defer self.workspace.allocator.free(resolved);

        var dir = self.workspace.openResolvedDir(self.io, resolved, true) catch {
            var file = self.workspace.openResolvedFile(self.io, resolved) catch |err| switch (err) {
                error.NotRegularFile => return .{ .exists = true },
                else => return .{ .exists = false },
            };
            file.close(self.io);
            return .{ .exists = true, .kind = .file };
        };
        defer dir.close(self.io);

        // One pass over the directory itself: the count is of direct children,
        // so there is no reason to descend into them.
        _ = allocator;
        var count: usize = 0;
        var entries = dir.iterate();
        while (entries.next(self.io) catch return .{ .exists = true, .kind = .directory, .entry_count = null }) |_| {
            count += 1;
        }
        return .{ .exists = true, .kind = .directory, .entry_count = count };
    }

    /// Maps path-resolution failure into an existence-check result.
    fn existsResolveError(err: anyerror) ports.PortError!ports.WorkspaceExistsResult {
        // For existence probes, path/safety resolution failures map to "missing".
        return switch (mapPortError(err)) {
            error.OutOfMemory => error.OutOfMemory,
            else => .{ .exists = false },
        };
    }

    /// Ensures a directory exists through this port implementation.
    fn ensureDir(ptr: *anyopaque, request: ports.WorkspaceEnsureDirRequest) ports.PortError!ports.WorkspaceEnsureDirResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.isCancelled()) return error.Cancelled;
        const resolved = self.workspace.resolveOutput(request.path) catch |err| return mapPortError(err);
        defer self.workspace.allocator.free(resolved);
        // Created component by component from a handle on the workspace root,
        // never by re-walking the path string from the process cwd.
        self.workspace.ensureResolvedDir(self.io, resolved) catch |err| return mapPortError(err);
        return .{};
    }

    /// Returns whether the active request has been cancelled.
    fn isCancelled(self: *Self) bool {
        return if (self.cancellation_token) |token| token.isCancelled() else false;
    }

    /// The port's `checkCancelled`: error.Cancelled once the request is cancelled.
    fn checkCancelled(ptr: *anyopaque) ports.PortError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.isCancelled()) return error.Cancelled;
    }

    /// Scans a directory through this port implementation.
    fn scanDirectory(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceDirectoryScanRequest) ports.PortError!ports.WorkspaceDirectoryScanResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *Self = @ptrCast(@alignCast(ptr));
        const resolved = if (request.for_output)
            self.workspace.resolveOutput(request.path) catch |err| return mapPortError(err)
        else
            self.workspace.resolve(request.path) catch |err| return mapPortError(err);
        defer self.workspace.allocator.free(resolved);
        var dir = self.workspace.openResolvedDir(self.io, resolved, true) catch |err| return mapPortError(err);
        defer dir.close(self.io);
        var walker = dir.walk(allocator) catch |err| return mapPortError(err);
        defer closeWalker(self.io, &walker);
        var entries: std.ArrayList(ports.WorkspaceDirectoryEntry) = .empty;
        var entries_owned = true;
        defer if (entries_owned) {
            for (entries.items) |entry| allocator.free(entry.path);
            entries.deinit(allocator);
        };
        while (walker.next(self.io) catch |err| return mapPortError(err)) |entry| {
            if (request.max_files) |max_files| if (entries.items.len >= max_files) break;
            if (entry.kind != .file) continue;
            if (request.suffix.len > 0 and !std.mem.endsWith(u8, entry.path, request.suffix)) continue;
            const path = allocator.dupe(u8, entry.path) catch return error.OutOfMemory;
            var path_owned = true;
            defer if (path_owned) allocator.free(path);
            // Walker entries use the OS separator; scan results are
            // workspace-relative logical paths, so normalize Windows `\` to
            // `/` for a stable cross-platform port contract.
            if (comptime std.fs.path.sep == '\\') std.mem.replaceScalar(u8, path, '\\', '/');
            try entries.append(allocator, .{ .path = path });
            path_owned = false;
        }
        const owned_entries = try entries.toOwnedSlice(allocator);
        entries_owned = false;
        return .{ .entries = owned_entries, .owns_memory = true };
    }
};

/// Releases a `std.Io.Dir.Walker` that may have stopped early. `deinit` frees
/// the walker's memory only; the directories it still has open below the
/// root (one per level it had entered) are closed here first. Without this,
/// every walk cut short by a file limit or an error leaks those descriptors
/// until the process runs out of them. The root directory is the caller's.
pub fn closeWalker(io: std.Io, walker: *std.Io.Dir.Walker) void {
    while (walker.inner.stack.items.len > 0) walker.leave(io);
    walker.deinit();
}

/// Maps filesystem and workspace safety failures to WorkspaceStore port errors.
/// Unrecognized errors collapse to Unavailable so callers see a stable surface.
pub fn mapPortError(err: anyerror) ports.PortError {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.FileNotFound,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.Timeout => error.Timeout,
        error.RequestTimeout => error.RequestTimeout,
        error.EndOfStream => error.EndOfStream,
        error.BrokenPipe => error.BrokenPipe,
        error.Cancelled => error.Cancelled,
        error.PathOutsideWorkspace => error.PathOutsideWorkspace,
        error.PathTooLong, error.NameTooLong => error.PathTooLong,
        error.EmptyPath => error.EmptyPath,
        error.ProtectedSourcePath => error.ProtectedSourcePath,
        error.UnsafeWindowsPath => error.UnsafeWindowsPath,
        error.StreamTooLong => error.StreamTooLong,
        error.InvalidArguments => error.InvalidRequest,
        else => error.Unavailable,
    };
}

test "filesystem workspace store existence treats non-oom resolve errors as missing" {
    try std.testing.expectError(error.OutOfMemory, Store.existsResolveError(error.OutOfMemory));
    const missing = try Store.existsResolveError(error.PathOutsideWorkspace);
    try std.testing.expect(!missing.exists);
}
