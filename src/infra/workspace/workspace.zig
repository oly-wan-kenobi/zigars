//! Workspace path sandbox: every user-supplied path is canonicalized and
//! re-checked against the workspace root before any filesystem access.
//! Symlinks are resolved through realpath; a path whose canonical form escapes
//! the root is rejected with PathOutsideWorkspace at resolution time, and so is
//! a symlink that cannot be canonicalized (dangling or looping), because a
//! backend handed that name would write through it. A path of
//! `max_path_bytes` or more is rejected with PathTooLong.
const std = @import("std");
const builtin = @import("builtin");

const artifact_paths = @import("../../domain/artifact_paths.zig");
const workspace_paths = @import("../../domain/workspace_paths.zig");
const workspace_scope = @import("../../domain/workspace_scope.zig");

/// Errors raised when workspace-relative paths cannot be made safe.
pub const WorkspaceError = error{
    /// The path is outside the workspace, holds a NUL byte, or goes through a
    /// symlink whose target cannot be canonicalized.
    PathOutsideWorkspace,
    /// The path is `max_path_bytes` or longer, as given or once joined to the
    /// root and normalized.
    PathTooLong,
    EmptyPath,
    /// An artifact output resolved to protected source (see
    /// domain/artifact_paths.zig): a Zig, ZON, or C-family source file outside
    /// the artifact roots, or anything under `.git/`.
    ProtectedSourcePath,
    /// On Windows, a path below the root names an NTFS alternate data stream
    /// (contains `:`) or a reserved device such as `NUL` or `COM1`, or has a
    /// component ending in a dot or a space, which Windows strips.
    UnsafeWindowsPath,
};

/// Everything path resolution can fail with. Callers convert this set to
/// port errors as it stands, so the resolver reports any other failure to
/// inspect a path as PathOutsideWorkspace.
pub const ResolveError = WorkspaceError || std.mem.Allocator.Error;

/// Raised by a read of something other than a regular file or a directory: a
/// FIFO, a socket, or a device node. A directory reports `error.IsDir`.
pub const NotRegularFileError = error{NotRegularFile};

/// Longest path, in bytes, that the resolver accepts, both as given and after
/// lexical normalization (see `workspace_paths.max_path_bytes`).
pub const max_path_bytes = workspace_paths.max_path_bytes;

/// Whether a write replaced an entry that was already at the output path.
pub const WriteOutcome = struct {
    replaced_existing: bool,
};

/// An opened, contained directory and the final name of a path inside it.
pub const ResolvedParent = struct {
    dir: std.Io.Dir,
    name: []const u8,
};

/// The host's path syntax, for the pure path policies in src/domain.
const path_platform: artifact_paths.Platform = if (builtin.os.tag == .windows) .windows else .posix;

/// How a write sets the mode of the file it puts in place (POSIX only).
pub const WriteOptions = struct {
    /// A file the write creates gets mode 0600 instead of the umask default.
    /// A regular file the write replaces keeps its own mode either way.
    owner_only: bool = false,
};

/// Owns canonical workspace roots and resolves all file access through them.
pub const Workspace = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    cache_root: []const u8,

    /// Canonicalizes the workspace and cache roots; caller must call deinit.
    /// root_input may be relative or absolute; it is resolved and then
    /// realpath'd so all subsequent containment checks use the canonical inode
    /// address. cache_input defaults to ".zigars-cache" inside root_input.
    /// Fails with PathOutsideWorkspace if cache_input resolves outside root.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, root_input: []const u8, cache_input: ?[]const u8) !Workspace {
        const root = try canonicalRoot(allocator, io, root_input);
        errdefer allocator.free(root);

        const cache_root = if (cache_input) |cache|
            try resolveOutputInsideRoot(allocator, io, root, cache)
        else
            try resolveOutputInsideRoot(allocator, io, root, ".zigars-cache");

        return .{
            .allocator = allocator,
            .io = io,
            .root = root,
            .cache_root = cache_root,
        };
    }

    /// Releases root strings owned by the workspace.
    pub fn deinit(self: *Workspace) void {
        self.allocator.free(self.root);
        self.allocator.free(self.cache_root);
    }

    /// Resolves an existing input path and rejects paths outside the workspace.
    /// Returned slice is allocator-owned; caller must free it.
    /// Symlinks that resolve inside the root are allowed; outside-pointing
    /// symlinks, and symlinks that cannot be canonicalized (dangling or
    /// looping), are rejected with PathOutsideWorkspace.
    pub fn resolve(self: Workspace, path: []const u8) ResolveError![]const u8 {
        return resolveInsideRoot(self.allocator, self.io, self.root, path);
    }

    /// Resolves an output path whose parent may not exist yet.
    /// The existing part of the path is canonicalized; a symlink in it that
    /// escapes the root is rejected. The final component and any missing
    /// parents need not exist, but none of them may be a symlink: a dangling
    /// symlink is refused, never returned as a path a backend could write
    /// through. Returned slice is allocator-owned; caller must free it.
    pub fn resolveOutput(self: Workspace, path: []const u8) ResolveError![]const u8 {
        return resolveOutputInsideRoot(self.allocator, self.io, self.root, path);
    }

    /// Resolves an output path for a generated artifact. Same as
    /// `resolveOutput`, and additionally rejects a canonical target that is
    /// protected source with ProtectedSourcePath. The check runs on the
    /// canonical path, so a symlink or `..` that lands on `src/main.zig` is
    /// refused as well. Returned slice is allocator-owned.
    pub fn resolveArtifactOutput(self: Workspace, path: []const u8) ResolveError![]const u8 {
        const resolved = try self.resolveOutput(path);
        errdefer self.allocator.free(resolved);
        if (self.isProtectedSource(resolved)) return WorkspaceError.ProtectedSourcePath;
        return resolved;
    }

    /// Resolves `path` to the directory entry it names without following that
    /// entry. The directory holding it is canonicalized like an output parent
    /// (it may be missing, and an in-workspace symlink in it is followed and
    /// re-checked); the final name is appended as spelled once the path is
    /// lexically normalized. A symlink at the name is therefore the entry
    /// itself, never its target: `deleteResolvedFile` removes the link, and
    /// the no-follow opens refuse it. The root itself names no entry and
    /// fails with PathOutsideWorkspace. Returned slice is allocator-owned.
    pub fn resolveEntry(self: Workspace, path: []const u8) ResolveError![]const u8 {
        const lexical = try lexicalInsideRoot(self.allocator, self.root, path);
        defer self.allocator.free(lexical);
        if (lexical.len <= self.root.len) return WorkspaceError.PathOutsideWorkspace;
        const parent = std.fs.path.dirname(lexical) orelse return WorkspaceError.PathOutsideWorkspace;
        const canonical_parent = try resolveCanonical(self.allocator, self.io, self.root, parent);
        defer self.allocator.free(canonical_parent);
        const joined = try std.fs.path.join(self.allocator, &.{ canonical_parent, std.fs.path.basename(lexical) });
        errdefer self.allocator.free(joined);
        if (!workspace_paths.withinLengthLimit(joined)) return WorkspaceError.PathTooLong;
        return joined;
    }

    /// `resolveEntry` held to the artifact policy: a result that is protected
    /// source fails with ProtectedSourcePath. For a file zigars owns and
    /// rewrites in place, such as the artifact registry, so a symlink or a
    /// FIFO planted at its name is neither followed nor written through. Read
    /// it with `readResolvedAlloc` and write it with `writeResolvedArtifact`.
    pub fn resolveArtifactEntry(self: Workspace, path: []const u8) ResolveError![]const u8 {
        const resolved = try self.resolveEntry(path);
        errdefer self.allocator.free(resolved);
        if (self.isProtectedSource(resolved)) return WorkspaceError.ProtectedSourcePath;
        return resolved;
    }

    /// True when the canonical absolute `resolved` path is protected source
    /// relative to this workspace root.
    pub fn isProtectedSource(self: Workspace, resolved: []const u8) bool {
        return artifact_paths.isProtectedSource(self.relative(resolved), path_platform);
    }

    /// Reads a workspace-relative file with a caller-supplied byte limit.
    ///
    /// The final component is opened relative to the canonicalized parent
    /// directory with symlink-following disabled, so a path that resolves
    /// inside the root during `resolve` but is swapped for an
    /// outside-pointing symlink before the open is rejected by the kernel
    /// rather than followed (TOCTOU containment).
    pub fn readFileAlloc(self: Workspace, io: std.Io, path: []const u8, max_bytes: usize) ![]u8 {
        const resolved = try self.resolve(path);
        defer self.allocator.free(resolved);
        return self.readResolvedAlloc(io, self.allocator, resolved, max_bytes);
    }

    /// Opens a canonical path returned by `resolve` or `resolveOutput` for
    /// reading through the contained parent handle, without following a
    /// final-component symlink and without blocking. Only a regular file
    /// opens: a directory fails with IsDir, and a FIFO, socket, or device
    /// with NotRegularFile (see `NotRegularFileError`). Caller closes the file.
    pub fn openResolvedFile(self: Workspace, io: std.Io, resolved: []const u8) !std.Io.File {
        var contained = try openContainedFinalComponent(io, self.root, resolved, false);
        defer contained.parent.close(io);
        return contained.openFileNoFollow(io);
    }

    /// Reads a canonical path returned by `resolve` or `resolveOutput` into
    /// `allocator`-owned memory, failing with StreamTooLong past `max_bytes`.
    /// Uses the same contained, no-follow open as `readFileAlloc`.
    pub fn readResolvedAlloc(self: Workspace, io: std.Io, allocator: std.mem.Allocator, resolved: []const u8, max_bytes: usize) ![]u8 {
        var file = try self.openResolvedFile(io, resolved);
        defer file.close(io);
        var file_reader = file.reader(io, &.{});
        return file_reader.interface.allocRemaining(allocator, .limited(max_bytes)) catch |err| switch (err) {
            error.ReadFailed => return file_reader.err.?,
            error.OutOfMemory, error.StreamTooLong => |e| return e,
        };
    }

    /// Deletes the entry at a path returned by `resolveEntry`. The unlink
    /// runs relative to the contained parent handle, so a parent directory
    /// swapped for an outside-pointing symlink is never followed; a symlink
    /// as the final component is removed itself, never its target. (A path
    /// from `resolve` has already followed a final symlink to its target.)
    pub fn deleteResolvedFile(self: Workspace, io: std.Io, resolved: []const u8) !void {
        var contained = try openContainedFinalComponent(io, self.root, resolved, false);
        defer contained.parent.close(io);
        try contained.parent.deleteFile(io, contained.name);
    }

    /// Opens the directory at a canonical path returned by `resolve` or
    /// `resolveOutput`: the root itself, or a child opened through the
    /// contained parent handle without following a final-component symlink.
    /// Caller closes the directory.
    pub fn openResolvedDir(self: Workspace, io: std.Io, resolved: []const u8, iterate: bool) !std.Io.Dir {
        if (std.mem.eql(u8, resolved, self.root)) return std.Io.Dir.openDirAbsolute(io, self.root, .{ .iterate = iterate });
        var contained = try openContainedFinalComponent(io, self.root, resolved, false);
        defer contained.parent.close(io);
        return contained.parent.openDir(io, contained.name, .{
            .iterate = iterate,
            // See ContainedTarget.openFileNoFollow for the Windows exception.
            .follow_symlinks = builtin.os.tag == .windows,
        });
    }

    /// Creates the directory at a canonical path returned by `resolveOutput`,
    /// and its missing parents. Each directory is created and entered from a
    /// handle on the one above it, starting at the root, and no step follows
    /// a symlink, so nothing is ever created outside the workspace.
    pub fn ensureResolvedDir(self: Workspace, io: std.Io, resolved: []const u8) !void {
        if (!isInside(self.root, resolved)) return WorkspaceError.PathOutsideWorkspace;
        var dir = try createContainedDirPath(io, self.root, resolved);
        dir.close(io);
    }

    /// Opens the directory that holds the canonical path `resolved` (from
    /// `resolveOutput` or `resolveArtifactOutput`), creating it and its
    /// missing parents as `ensureResolvedDir` does: from a handle on the
    /// root, one component at a time, never following a symlink. For a file
    /// opened once and kept, such as the audit log, so no path string is
    /// walked again after resolution. Caller closes `dir`; `name` borrows
    /// the final component from `resolved`.
    pub fn openResolvedParent(self: Workspace, io: std.Io, resolved: []const u8) !ResolvedParent {
        const contained = try openContainedFinalComponent(io, self.root, resolved, true);
        return .{ .dir = contained.parent, .name = contained.name };
    }

    /// Atomically writes generated bytes to `resolved`, a path from
    /// `resolveArtifactEntry` or `resolveArtifactOutput`, refusing protected
    /// source as `writeArtifactFile` does. The write goes through the
    /// contained parent handle, and the closing rename replaces whatever
    /// entry is at the name: a symlink there is replaced, never written
    /// through.
    pub fn writeResolvedArtifact(self: Workspace, io: std.Io, resolved: []const u8, bytes: []const u8) !WriteOutcome {
        return self.writeResolvedArtifactWith(io, resolved, bytes, .{});
    }

    /// `writeResolvedArtifact` with explicit write options.
    pub fn writeResolvedArtifactWith(self: Workspace, io: std.Io, resolved: []const u8, bytes: []const u8, options: WriteOptions) !WriteOutcome {
        if (!isInside(self.root, resolved)) return WorkspaceError.PathOutsideWorkspace;
        if (self.isProtectedSource(resolved)) return WorkspaceError.ProtectedSourcePath;
        return self.writeResolved(io, resolved, bytes, options);
    }

    /// Atomically writes a workspace-relative output file, creating parents as needed.
    ///
    /// The atomic file is created relative to the canonicalized parent
    /// directory and materialized with a rename, which replaces an
    /// outside-pointing final-component symlink instead of writing through
    /// it. Containment is therefore enforced against the canonical parent
    /// inode rather than a re-walked path string.
    ///
    /// This writes source when asked: only apply-gated source mutations may
    /// call it. Generated output goes through `writeArtifactFile`.
    pub fn writeFile(self: Workspace, io: std.Io, path: []const u8, bytes: []const u8) !void {
        _ = try self.writeFileOutcome(io, path, bytes);
    }

    /// `writeFile`, also reporting whether an existing entry was replaced.
    pub fn writeFileOutcome(self: Workspace, io: std.Io, path: []const u8, bytes: []const u8) !WriteOutcome {
        const resolved = try self.resolveOutput(path);
        defer self.allocator.free(resolved);
        return self.writeResolved(io, resolved, bytes, .{});
    }

    /// Atomically writes a generated artifact like `writeFile`, but refuses a
    /// canonical target that is protected source with ProtectedSourcePath.
    pub fn writeArtifactFile(self: Workspace, io: std.Io, path: []const u8, bytes: []const u8) !void {
        _ = try self.writeArtifactFileOutcome(io, path, bytes);
    }

    /// `writeArtifactFile`, also reporting whether an existing entry was replaced.
    pub fn writeArtifactFileOutcome(self: Workspace, io: std.Io, path: []const u8, bytes: []const u8) !WriteOutcome {
        return self.writeArtifactFileWith(io, path, bytes, .{});
    }

    /// `writeArtifactFileOutcome` with explicit write options.
    pub fn writeArtifactFileWith(self: Workspace, io: std.Io, path: []const u8, bytes: []const u8, options: WriteOptions) !WriteOutcome {
        const resolved = try self.resolveArtifactOutput(path);
        defer self.allocator.free(resolved);
        return self.writeResolved(io, resolved, bytes, options);
    }

    /// Writes `bytes` to an already-resolved canonical output path. The new
    /// file takes the place of the old one, so it is given the old file's
    /// permission bits first: an atomic replace must not widen a 0600 file to
    /// the umask default or drop a script's execute bit.
    fn writeResolved(self: Workspace, io: std.Io, resolved: []const u8, bytes: []const u8, options: WriteOptions) !WriteOutcome {
        // Keep this logic centralized so callers observe one consistent behavior path.
        var contained = try openContainedFinalComponent(io, self.root, resolved, true);
        defer contained.parent.close(io);

        var atomic = try contained.parent.createFileAtomic(io, contained.name, .{
            .replace = true,
        });
        defer atomic.deinit(io);
        if (writePermissions(io, contained.parent, contained.name, options)) |permissions| {
            try atomic.file.setPermissions(io, permissions);
        }
        var buffer: [1024]u8 = undefined;
        var writer = atomic.file.writer(io, &buffer);
        try writer.interface.writeAll(bytes);
        try writer.flush();
        // Sampled just before the rename; a concurrent creator can make this
        // stale, which only affects the reported flag, never the write.
        const replaced_existing = entryExists(io, contained.parent, contained.name);
        try atomic.replace(io);
        return .{ .replaced_existing = replaced_existing };
    }

    /// Returns a workspace-relative view when `abs_path` is below the root.
    pub fn relative(self: Workspace, abs_path: []const u8) []const u8 {
        if (!isInside(self.root, abs_path)) return abs_path;
        if (abs_path.len == self.root.len) return ".";
        return abs_path[self.root.len + 1 ..];
    }
};

/// Canonical absolute form of a workspace root argument: resolved against the
/// process cwd when relative, then realpath'd. `Workspace.init` uses the same
/// form, so callers can vet a root (see `broadScope`) before serving it.
/// Returned slice is allocator-owned.
pub fn canonicalRoot(allocator: std.mem.Allocator, io: std.Io, root_input: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];
    const lexical_root = if (std.fs.path.isAbsolute(root_input))
        try std.fs.path.resolve(allocator, &.{root_input})
    else
        try std.fs.path.resolve(allocator, &.{ cwd, root_input });
    defer allocator.free(lexical_root);
    return realPathFileAbsoluteOwned(allocator, io, lexical_root);
}

/// Classifies a canonical workspace root (from `canonicalRoot`) as too broad
/// to serve: a filesystem root, the home directory, or an ancestor of it (see
/// domain/workspace_scope.zig). `home` is the raw home directory value
/// (`HOME`, or `USERPROFILE` on Windows); a null, empty, or relative value
/// skips the home checks. The home directory is realpath'd so a symlinked
/// home still matches, falling back to its lexical form when it does not exist.
pub fn broadScope(allocator: std.mem.Allocator, io: std.Io, canonical_root: []const u8, home: ?[]const u8) !?workspace_scope.BroadWorkspace {
    const platform: workspace_scope.Platform = if (builtin.os.tag == .windows) .windows else .posix;
    const home_input = home orelse return workspace_scope.classify(canonical_root, null, platform);
    if (home_input.len == 0 or !std.fs.path.isAbsolute(home_input)) return workspace_scope.classify(canonical_root, null, platform);
    const lexical_home = try std.fs.path.resolve(allocator, &.{home_input});
    defer allocator.free(lexical_home);
    const real_home = realPathFileAbsoluteOwned(allocator, io, lexical_home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    defer if (real_home) |owned| allocator.free(owned);
    return workspace_scope.classify(canonical_root, real_home orelse lexical_home, platform);
}

/// Resolves an existing input path inside root; returned slice is allocator-owned.
/// Containment is enforced on the canonical path so symlinks that escape the
/// root are rejected. A final component that does not exist yet resolves to
/// its canonical parent plus the name, and a genuinely missing file then
/// surfaces as FileNotFound on open. The caller must free the returned slice.
fn resolveInsideRoot(allocator: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8) ResolveError![]const u8 {
    return resolveCanonical(allocator, io, root, path);
}

/// Resolves an output path inside root; the final component and any number of
/// parents need not exist yet. The existing part is canonicalized, so a
/// symlinked ancestor that escapes the root is rejected, and no missing
/// component may be a symlink. Returned slice is allocator-owned.
fn resolveOutputInsideRoot(allocator: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8) ResolveError![]const u8 {
    return resolveCanonical(allocator, io, root, path);
}

/// Canonicalizes `path` against `root`: the returned allocator-owned absolute
/// path is inside `root` and, when it was resolved, none of its components was
/// a symlink.
///
/// The longest prefix that exists is realpath'd and re-checked against `root`,
/// so a symlink in it is followed to its target and rejected when the target
/// is outside. Every component after that prefix must be absent. A symlink
/// that realpath cannot canonicalize (dangling, or looping) is rejected: it
/// names no file inside the workspace, and a backend handed that name would
/// create the link's target, wherever it points.
///
/// The walk towards the root is a loop, and `max_path_bytes` bounds both the
/// path and the number of steps, so no input can exhaust the stack.
fn resolveCanonical(allocator: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8) ResolveError![]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const resolved = try lexicalInsideRoot(allocator, root, path);
    defer allocator.free(resolved);

    // `existing_len` shrinks by one component per step until
    // `resolved[0..existing_len]` canonicalizes. It never drops below the
    // root, which exists.
    var existing_len: usize = resolved.len;
    while (true) {
        const candidate = resolved[0..existing_len];
        if (try realPathIfExists(allocator, io, candidate)) |real| {
            var real_owned = true;
            defer if (real_owned) allocator.free(real);
            if (!isInside(root, real)) return WorkspaceError.PathOutsideWorkspace;
            if (existing_len == resolved.len) {
                real_owned = false;
                return real;
            }
            // `resolved` is lexically normal, so the missing tail holds no `..`
            // and the joined path stays below the canonical prefix.
            const joined = try std.fs.path.join(allocator, &.{ real, resolved[existing_len + 1 ..] });
            std.debug.assert(isInside(root, joined));
            return joined;
        }
        try requireAbsent(io, candidate);
        if (existing_len <= root.len) return WorkspaceError.PathOutsideWorkspace;
        const parent = std.fs.path.dirname(candidate) orelse return WorkspaceError.PathOutsideWorkspace;
        if (!isInside(root, parent)) return WorkspaceError.PathOutsideWorkspace;
        existing_len = parent.len;
    }
}

/// The lexical checks every resolution starts with. `path` must be non-empty,
/// shorter than `max_path_bytes`, and free of NUL bytes; joined to `root` and
/// normalized, it must stay inside `root`, below the length cap, and within
/// the platform's name rules. Returns the normalized absolute path,
/// allocator-owned; nothing on disk is consulted.
fn lexicalInsideRoot(allocator: std.mem.Allocator, root: []const u8, path: []const u8) ResolveError![]u8 {
    if (path.len == 0) return WorkspaceError.EmptyPath;
    if (!workspace_paths.withinLengthLimit(path)) return WorkspaceError.PathTooLong;
    // Refused here, once, for readers and writers alike: whatever is handed
    // this path later (a system call, a backend's argv) stops at the NUL and
    // acts on a shorter path than the one the policy checks looked at.
    if (workspace_paths.containsNul(path)) return WorkspaceError.PathOutsideWorkspace;
    const resolved = if (std.fs.path.isAbsolute(path))
        try std.fs.path.resolve(allocator, &.{path})
    else
        try std.fs.path.resolve(allocator, &.{ root, path });
    errdefer allocator.free(resolved);

    if (!isInside(root, resolved)) return WorkspaceError.PathOutsideWorkspace;
    if (!workspace_paths.withinLengthLimit(resolved)) return WorkspaceError.PathTooLong;
    try checkPlatformPath(root, resolved);
    return resolved;
}

/// Realpath of `absolute_path`, or null when it cannot be canonicalized: it,
/// or something on the way to it, is missing, unreadable, or a symlink that
/// leads nowhere. `requireAbsent` then decides whether that is an acceptable
/// absence.
fn realPathIfExists(allocator: std.mem.Allocator, io: std.Io, absolute_path: []const u8) std.mem.Allocator.Error!?[]u8 {
    return realPathFileAbsoluteOwned(allocator, io, absolute_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// Confirms that nothing a writer could follow exists at `absolute_path`,
/// which realpath could not canonicalize, so the resolver may treat it as a
/// component still to be created. An entry that is there but has no canonical
/// form is refused: in practice a dangling or looping symlink, which a writer
/// would follow out of the path it was given. The probe is `readlink`, which
/// never follows the final component.
fn requireAbsent(io: std.Io, absolute_path: []const u8) WorkspaceError!void {
    var target: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = std.Io.Dir.readLinkAbsolute(io, absolute_path, &target) catch |err| switch (err) {
        // Missing, below a non-directory, or a name the file system cannot hold.
        error.FileNotFound, error.NotDir, error.NameTooLong, error.BadPathName => return,
        // Below a directory this process may not search. Nothing can be
        // created or followed there either; the access that comes next
        // reports the permission error.
        error.AccessDenied, error.PermissionDenied => return,
        // Present after all (NotLink: a non-symlink that appeared once
        // realpath had failed), reached only through a symlink loop, or
        // impossible to inspect. Unknown is not absent.
        else => return WorkspaceError.PathOutsideWorkspace,
    };
    return WorkspaceError.PathOutsideWorkspace;
}

/// Mode for the file a write puts at `name` in `dir`: the permission bits of
/// the regular file it replaces (without setuid, setgid or sticky, which a
/// content change drops anyway), 0600 for a new file when `owner_only` is
/// set, or null for the creation default. POSIX only; null elsewhere.
fn writePermissions(io: std.Io, dir: std.Io.Dir, name: []const u8, options: WriteOptions) ?std.Io.File.Permissions {
    const Permissions = std.Io.File.Permissions;
    if (comptime builtin.os.tag == .windows or !@hasDecl(Permissions, "fromMode")) return null;
    const new_file: ?Permissions = if (options.owner_only) .fromMode(0o600) else null;
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return new_file;
    if (stat.kind != .file) return new_file;
    return .fromMode(stat.permissions.toMode() & 0o777);
}

/// True when an entry of any kind, including a symlink, exists at `name` in
/// `dir`. Never follows a symlink.
fn entryExists(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    var target: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = dir.readLink(io, name, &target) catch |err| return err == error.NotLink;
    return true;
}

/// Returns an allocator-owned canonical path; fails if the path does not exist.
/// The extra dupe is needed because realPathFileAbsoluteAlloc may return a
/// sentinel-terminated slice that is freed by the defer, so we take ownership.
fn realPathFileAbsoluteOwned(allocator: std.mem.Allocator, io: std.Io, absolute_path: []const u8) ![]u8 {
    const sentinel_path = try std.Io.Dir.realPathFileAbsoluteAlloc(io, absolute_path, allocator);
    defer allocator.free(sentinel_path);
    return try allocator.dupe(u8, sentinel_path[0..sentinel_path.len]);
}

/// A final path component pinned to an opened, contained parent directory.
///
/// `parent` is the already-canonicalized parent directory opened as a handle;
/// the handle pins that inode so subsequent `openat`/atomic-create operations
/// resolve relative to it rather than re-walking a path string. `name`
/// borrows the final component from the caller-owned canonical path.
const ContainedTarget = struct {
    parent: std.Io.Dir,
    name: []const u8,

    /// Opens the final component relative to the pinned parent without
    /// following a final-component symlink, so a swap to an outside-pointing
    /// symlink after canonicalization is rejected at open time.
    ///
    /// The open never blocks and only a regular file is returned. A FIFO with
    /// no writer would otherwise park the calling thread in `open` for good;
    /// with O_NONBLOCK it opens at once and the type check on the handle then
    /// refuses it, together with sockets and device nodes (NotRegularFile)
    /// and directories (IsDir).
    fn openFileNoFollow(self: ContainedTarget, io: std.Io) !std.Io.File {
        if (builtin.os.tag == .windows) {
            // Zig 0.16's no-follow open on Windows yields a handle whose
            // async flag the std file readers cannot service: reads panic
            // with `.PENDING => unreachable` in readFilePositionalWindows.
            // Use the default open there. Windows symlink creation requires
            // elevation or developer mode, and containment is still enforced
            // against the canonical pinned parent directory handle.
            const file = try self.parent.openFile(io, self.name, .{ .allow_directory = false });
            return regularFileOnly(io, file);
        }
        // std.Io offers no non-blocking open, so this goes to openat directly.
        // std.posix asserts that a path holds no NUL where std.Io reports
        // BadPathName; the resolver refuses such paths, and this keeps the
        // error for a caller that built `resolved` some other way.
        if (workspace_paths.containsNul(self.name)) return error.BadPathName;
        var flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
        if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;
        if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
        // Belt-and-suspenders on operating systems that enforce it
        // (e.g. FreeBSD); elsewhere NOFOLLOW plus the canonical parent
        // provides containment.
        if (@hasField(std.posix.O, "RESOLVE_BENEATH")) flags.RESOLVE_BENEATH = true;
        const fd = try std.posix.openat(self.parent.handle, self.name, flags, 0);
        // O_NONBLOCK stays set: it has no effect on reads of a regular file,
        // the only kind returned.
        return regularFileOnly(io, .{ .handle = fd, .flags = .{ .nonblocking = false } });
    }
};

/// Returns `file` when it is a regular file. Anything else is closed and
/// reported: IsDir for a directory, NotRegularFile for the rest. The check is
/// on the open handle, so it describes what was opened, not what the name
/// points at by now.
fn regularFileOnly(io: std.Io, file: std.Io.File) !std.Io.File {
    errdefer file.close(io);
    const stat = try file.stat(io);
    return switch (stat.kind) {
        .file => file,
        .directory => error.IsDir,
        else => error.NotRegularFile,
    };
}

/// Opens the canonicalized parent of `resolved` and pins its final component.
///
/// `resolved` must already be a canonical absolute path inside `root` (as
/// produced by `resolve`/`resolveOutput`). The parent directory is opened as a
/// handle and re-verified to live inside `root`, which both pins intermediate
/// components against a TOCTOU swap and rejects a path whose parent escapes the
/// workspace (for example the workspace root itself, whose parent is outside).
///
/// When `create_parents` is set, missing parent directories are created by
/// `createContainedDirPath`, which never follows a symlink, so `make_path`
/// semantics for writes cannot materialize a directory outside the root.
fn openContainedFinalComponent(io: std.Io, root: []const u8, resolved: []const u8, create_parents: bool) !ContainedTarget {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const parent_path = std.fs.path.dirname(resolved) orelse return WorkspaceError.PathOutsideWorkspace;
    if (!isInside(root, parent_path)) return WorkspaceError.PathOutsideWorkspace;
    const name = std.fs.path.basename(resolved);
    if (name.len == 0) return WorkspaceError.EmptyPath;
    if (create_parents) {
        return .{ .parent = try createContainedDirPath(io, root, parent_path), .name = name };
    }
    const parent = try std.Io.Dir.openDirAbsolute(io, parent_path, .{
        // See ContainedTarget.openFileNoFollow for the Windows exception.
        .follow_symlinks = builtin.os.tag == .windows,
    });
    errdefer parent.close(io);
    try verifyHandleInside(io, root, parent);
    return .{ .parent = parent, .name = name };
}

/// Opens the directory `dir_path`, a canonical path equal to or below `root`,
/// creating whichever of its components are missing. Caller closes the result.
///
/// The walk starts from a handle on the root and takes one component at a
/// time: open it without following a symlink, or create it and then open it.
/// A component swapped for a symlink after resolution therefore stops the
/// walk (NotDir or SymLinkLoop) before anything is created through it, which
/// a `mkdir -p` on the path string would not. The handle reached is checked
/// against `root` once more before it is returned.
fn createContainedDirPath(io: std.Io, root: []const u8, dir_path: []const u8) !std.Io.Dir {
    std.debug.assert(isInside(root, dir_path));
    var current = try std.Io.Dir.openDirAbsolute(io, root, .{});
    errdefer current.close(io);
    try verifyHandleInside(io, root, current);
    if (dir_path.len > root.len) {
        const open_options: std.Io.Dir.OpenOptions = .{
            // See ContainedTarget.openFileNoFollow for the Windows exception.
            .follow_symlinks = builtin.os.tag == .windows,
        };
        var components = std.mem.tokenizeAny(u8, dir_path[root.len + 1 ..], if (builtin.os.tag == .windows) "\\/" else "/");
        while (components.next()) |component| {
            const next = current.openDir(io, component, open_options) catch |err| switch (err) {
                error.FileNotFound => created: {
                    current.createDir(io, component, .default_dir) catch |create_err| switch (create_err) {
                        // Another writer created it first; open what is there.
                        error.PathAlreadyExists => {},
                        else => |e| return e,
                    };
                    break :created try current.openDir(io, component, open_options);
                },
                else => |e| return e,
            };
            current.close(io);
            current = next;
        }
        try verifyHandleInside(io, root, current);
    }
    return current;
}

/// Re-checks the real path of an opened directory handle against `root`.
/// `parent_path` was canonical when it was resolved, but an intermediate
/// component could have been swapped for a symlink before the open; the
/// handle's own path (from /proc/self/fd on Linux, F_GETPATH on macOS) shows
/// where the open actually landed. Skipped on Windows, whose handle paths use
/// a different spelling, and where the OS cannot report a handle's path.
fn verifyHandleInside(io: std.Io, root: []const u8, dir: std.Io.Dir) !void {
    if (builtin.os.tag == .windows) return;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &buffer) catch |err| switch (err) {
        error.OperationUnsupported => return,
        else => |e| return e,
    };
    if (!isInside(root, buffer[0..len])) return WorkspaceError.PathOutsideWorkspace;
}

/// Applies the platform's path-name rules to a lexically resolved path that
/// is already inside `root`. On Windows, rejects alternate data streams,
/// reserved device names, and names ending in a dot or a space below the
/// root; elsewhere those are ordinary names.
fn checkPlatformPath(root: []const u8, resolved: []const u8) WorkspaceError!void {
    if (builtin.os.tag != .windows) return;
    return checkWindowsBelowRoot(root, resolved);
}

/// The Windows half of `checkPlatformPath`, callable on every OS so tests
/// exercise it. `resolved` must be inside `root`.
pub fn checkWindowsBelowRoot(root: []const u8, resolved: []const u8) WorkspaceError!void {
    if (resolved.len <= root.len + 1) return;
    if (workspace_paths.checkWindowsRelative(resolved[root.len + 1 ..]) != null) return WorkspaceError.UnsafeWindowsPath;
}

/// True when `path` is exactly `root` or a descendant separated by a path
/// separator. Compares ASCII case-insensitively on Windows.
pub fn isInside(root: []const u8, path: []const u8) bool {
    return workspace_paths.isInside(root, path, std.fs.path.sep, builtin.os.tag == .windows);
}

test "resolve keeps paths inside workspace" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    const root = try std.fs.path.join(allocator, &.{ base_z[0..], "root" });

    const child = try resolveInsideRoot(allocator, io, root, "src/main.zig");
    try std.testing.expect(isInside(root, child));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, resolveInsideRoot(allocator, io, root, "../outside.zig"));
}

test "resolve propagates allocation failure while canonicalizing existing files" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const root = try std.fs.path.join(allocator, &.{ base_z[0..], "root" });
    defer allocator.free(root);

    var saw_success = false;
    var saw_oom = false;
    for (0..32) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const result = resolveInsideRoot(failing.allocator(), io, root, "src/main.zig");
        if (result) |resolved| {
            failing.allocator().free(resolved);
            saw_success = true;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_success);
    try std.testing.expect(saw_oom);
}

test "contained open rejects a final component swapped to an outside symlink after resolve" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A real file inside the root, and an attacker-controlled target outside it.
    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub const internal = true;\n" });
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/evil.zig", .data = "pub const escaped = true;\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const target_inside = try std.fs.path.join(allocator, &.{ root, "src", "main.zig" });
    defer allocator.free(target_inside);
    const outside_file = try std.fs.path.join(allocator, &.{ base, "outside", "evil.zig" });
    defer allocator.free(outside_file);

    // Time-of-check: canonicalize while the path is still a real inside file.
    const canonical = try resolveInsideRoot(allocator, io, root, "src/main.zig");
    defer allocator.free(canonical);
    try std.testing.expectEqualStrings(target_inside, canonical);

    // Time-of-use swap: the final component is replaced with a symlink that
    // points outside the workspace, simulating a racing attacker winning the
    // TOCTOU window between resolve and open.
    try std.Io.Dir.cwd().deleteFile(io, canonical);
    try std.Io.Dir.symLinkAbsolute(io, outside_file, canonical, .{});

    // Post-fix containment: opening the final component relative to the pinned
    // canonical parent with symlink-following disabled rejects the swap instead
    // of reading the outside file.
    var contained = try openContainedFinalComponent(io, root, canonical, false);
    defer contained.parent.close(io);
    try std.testing.expectError(error.SymLinkLoop, contained.openFileNoFollow(io));

    // Control proving the pre-fix open strategy was exploitable: re-walking the
    // canonical string with symlink-following enabled (the old behavior) follows
    // the swapped symlink straight out of the workspace. If `readFileAlloc` is
    // ever reverted to that strategy this divergence is the regression signal.
    var followed = try std.Io.Dir.cwd().openFile(io, canonical, .{});
    defer followed.close(io);
    var reader = followed.reader(io, &.{});
    const leaked = try reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(leaked);
    try std.testing.expectEqualStrings("pub const escaped = true;\n", leaked);
}
