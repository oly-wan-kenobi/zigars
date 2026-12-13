//! WorkspaceScanner port implementation: walks workspace directories and
//! collects .zig source files, skipping cache and build-output paths as
//! classified by the domain analysis policy.
const std = @import("std");

const ports = @import("../../app/ports.zig");
const workspace_mod = @import("workspace.zig");
const zig_analysis = @import("../../domain/zig/analysis.zig");
const filesystem = @import("filesystem.zig");

/// WorkspaceScanner port that walks workspace directories and returns Zig files.
pub const Scanner = struct {
    workspace: *workspace_mod.Workspace,
    io: std.Io,

    const Self = @This();

    /// Stores borrowed workspace pointer and I/O handle for later scans.
    pub fn init(workspace: *workspace_mod.Workspace, io: std.Io) Self {
        return .{
            .workspace = workspace,
            .io = io,
        };
    }

    /// Exposes this scanner through the WorkspaceScanner vtable.
    pub fn port(self: *Self) ports.WorkspaceScanner {
        return .{
            .ptr = self,
            .vtable = &.{
                .scan_zig_files = scanZigFiles,
            },
        };
    }

    /// Scans Zig source files under the workspace (or a prefix sub-path) and
    /// returns an allocator-owned result; call result.deinit(allocator) to free.
    /// Directories excluded by zig_analysis.skipWorkspacePath (e.g. .zig-cache,
    /// zig-out, .git) are not entered. The whole tree is walked and the paths
    /// are sorted before `max_files` is applied, so a capped listing is the
    /// same on every run and reports `truncated` with the uncapped count.
    /// A subdirectory that cannot be opened or read (permission denied, or
    /// removed during the walk) is skipped and reported in
    /// `unreadable_dir_count`/`unreadable_dirs` rather than failing the scan.
    fn scanZigFiles(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        request: ports.WorkspaceScanRequest,
    ) ports.PortError!ports.WorkspaceScanResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *Self = @ptrCast(@alignCast(ptr));
        const resolved_prefix = if (request.path_prefix.len == 0)
            try self.workspace.resolve(".")
        else
            self.workspace.resolve(request.path_prefix) catch |err| return filesystem.mapPortError(err);
        defer self.workspace.allocator.free(resolved_prefix);

        // Contained open: the root itself, or a prefix opened through its
        // verified parent without following a final-component symlink.
        var dir = self.workspace.openResolvedDir(self.io, resolved_prefix, true) catch |err| return filesystem.mapPortError(err);
        defer dir.close(self.io);

        var walker = dir.walkSelectively(allocator) catch return error.OutOfMemory;
        defer {
            // The walker frees its memory but not the directories it still has
            // open after an early return; `leave` closes all but the root.
            while (walker.stack.items.len > 0) walker.leave(self.io);
            walker.deinit();
        }

        var files: std.ArrayList(ports.WorkspaceScanFile) = .empty;
        errdefer {
            for (files.items) |file| allocator.free(file.path);
            files.deinit(allocator);
        }
        var unreadable: UnreadableDirs = .{};
        errdefer unreadable.deinit(allocator);
        while (true) {
            // `next` drops a directory it fails to read from the walk, so the
            // walk can go on without it.
            const maybe_entry = walker.next(self.io) catch |err| {
                if (!isUnreadableDirError(err)) return filesystem.mapPortError(err);
                try unreadable.record(allocator, null);
                continue;
            };
            const entry = maybe_entry orelse break;
            switch (entry.kind) {
                .directory => {
                    if (zig_analysis.skipWorkspacePath(entry.path)) continue;
                    walker.enter(self.io, entry) catch |err| {
                        if (!isUnreadableDirError(err)) return filesystem.mapPortError(err);
                        try unreadable.record(allocator, entry.path);
                    };
                },
                .file => {
                    if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
                    if (zig_analysis.skipWorkspacePath(entry.path)) continue;
                    const rel = try allocator.dupe(u8, entry.path);
                    var rel_owned = true;
                    defer if (rel_owned) allocator.free(rel);
                    try files.append(allocator, .{ .path = rel });
                    rel_owned = false;
                },
                else => {},
            }
        }

        std.mem.sort(ports.WorkspaceScanFile, files.items, {}, pathLessThan);
        const matched = files.items.len;
        const kept = @min(matched, request.max_files orelse matched);
        for (files.items[kept..]) |file| allocator.free(file.path);
        files.shrinkRetainingCapacity(kept);

        const unreadable_dirs = try unreadable.paths.toOwnedSlice(allocator);
        errdefer {
            for (unreadable_dirs) |path| allocator.free(path);
            allocator.free(unreadable_dirs);
        }
        return .{
            .files = try files.toOwnedSlice(allocator),
            .owns_memory = true,
            .truncated = kept < matched,
            .matched_file_count = matched,
            .unreadable_dir_count = unreadable.count,
            .unreadable_dirs = unreadable_dirs,
        };
    }

    fn pathLessThan(_: void, a: ports.WorkspaceScanFile, b: ports.WorkspaceScanFile) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

/// Errors that make one directory unreadable without saying anything about
/// the rest of the tree: the walk skips that directory and goes on. Anything
/// else (out of memory, cancellation, descriptor exhaustion) ends the scan.
fn isUnreadableDirError(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied,
        error.PermissionDenied,
        error.FileNotFound,
        error.NotDir,
        error.SymLinkLoop,
        error.NoDevice,
        => true,
        else => false,
    };
}

/// Skipped directories: a count and the first few paths.
const UnreadableDirs = struct {
    count: usize = 0,
    paths: std.ArrayList([]const u8) = .empty,

    /// Counts one skipped directory and keeps a copy of its path while
    /// fewer than `max_unreadable_dir_samples` are kept.
    fn record(self: *UnreadableDirs, allocator: std.mem.Allocator, path: ?[]const u8) !void {
        self.count += 1;
        const name = path orelse return;
        if (self.paths.items.len >= ports.WorkspaceScanResult.max_unreadable_dir_samples) return;
        const copy = try allocator.dupe(u8, name);
        errdefer allocator.free(copy);
        try self.paths.append(allocator, copy);
    }

    fn deinit(self: *UnreadableDirs, allocator: std.mem.Allocator) void {
        for (self.paths.items) |path| allocator.free(path);
        self.paths.deinit(allocator);
    }
};
