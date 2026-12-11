//! ToolchainVersionProbe port implementation: answers "which Zig does this
//! project build with?" by running `zig version` through the CommandRunner
//! port and caching the answer for the server lifetime.
//!
//! The cache key covers everything that can change which executable a bare
//! `zig` resolves to: the configured zig path, the PATH handed to managed
//! child processes, and the resolved executable's identity (path, inode,
//! size, and mtime, following symlinks). A version manager that re-points a
//! symlink, a new `--zig-path`, or a different PATH therefore invalidates the
//! entry on the next lookup without any explicit flush.
//!
//! The executable is looked up the way the command runner finds it: commands
//! run with the workspace root as their working directory, so a relative zig
//! path (or a relative PATH entry) is resolved against that directory, not
//! against the directory the server was started from.
const std = @import("std");

const ports = @import("../../app/ports.zig");

/// Zig release whose `std.zig.Ast` parser is compiled into this binary.
pub const parser_zig_version: []const u8 = @import("builtin").zig_version_string;

/// Upper bound for one `zig version` probe; the version answer is instant
/// unless the toolchain is broken.
pub const probe_timeout_ms: u64 = 5_000;

/// Process-wide cache state owned by bootstrap runtime state.
pub const State = struct {
    mutex: std.atomic.Mutex = .unlocked,
    entry: ?Entry = null,
    /// Number of `zig version` runs that refreshed the entry.
    probes: usize = 0,
    /// Number of lookups answered from a matching entry.
    hits: usize = 0,

    /// One cached answer; strings are owned by the State allocator.
    const Entry = struct {
        key: u64,
        version: ?[]u8 = null,
        unavailable_reason: ?[]u8 = null,

        /// Frees the owned strings.
        fn deinit(self: Entry, allocator: std.mem.Allocator) void {
            if (self.version) |value| allocator.free(value);
            if (self.unavailable_reason) |value| allocator.free(value);
        }
    };

    /// Releases the cached entry and resets counters.
    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        if (self.entry) |entry| entry.deinit(allocator);
        self.* = .{};
    }

    /// Replaces the cached entry with an answer for `key`. Copies `version`
    /// and `reason` with `allocator`; on allocation failure the old entry stays.
    pub fn store(self: *State, allocator: std.mem.Allocator, key: u64, version: ?[]const u8, reason: ?[]const u8) !void {
        const owned_version = if (version) |value| try allocator.dupe(u8, value) else null;
        errdefer if (owned_version) |value| allocator.free(value);
        const owned_reason = if (reason) |value| try allocator.dupe(u8, value) else null;
        self.lock();
        defer self.unlock();
        if (self.entry) |old| old.deinit(allocator);
        self.entry = .{ .key = key, .version = owned_version, .unavailable_reason = owned_reason };
        self.probes += 1;
    }

    /// Copies the entry for `key` into a caller-owned result, or returns null
    /// when no entry matches.
    pub fn lookup(self: *State, allocator: std.mem.Allocator, key: u64) !?ports.ToolchainVersionResult {
        self.lock();
        defer self.unlock();
        const entry = self.entry orelse return null;
        if (entry.key != key) return null;
        const version = if (entry.version) |value| try allocator.dupe(u8, value) else null;
        errdefer if (version) |value| allocator.free(value);
        const reason = if (entry.unavailable_reason) |value| try allocator.dupe(u8, value) else null;
        self.hits += 1;
        return .{
            .status = if (version != null) .cached else .unavailable,
            .parser_version = parser_zig_version,
            .version = version,
            .unavailable_reason = reason,
            .owns_memory = true,
        };
    }

    /// Acquires the short internal spin lock.
    fn lock(self: *State) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    /// Releases the internal spin lock.
    fn unlock(self: *State) void {
        self.mutex.unlock();
    }
};

/// ToolchainVersionProbe port over the shared cache State.
pub const Probe = struct {
    /// Allocator that owns cached strings (the runtime allocator).
    cache_allocator: std.mem.Allocator,
    state: *State,
    command_runner: ports.CommandRunner,
    io: std.Io,
    cwd: []const u8,
    zig_path: []const u8,
    /// PATH handed to managed child processes; null when unknown.
    path_env: ?[]const u8,

    const Self = @This();

    /// Stores borrowed dependencies; every slice must outlive the Probe.
    pub fn init(
        cache_allocator: std.mem.Allocator,
        state: *State,
        command_runner: ports.CommandRunner,
        io: std.Io,
        cwd: []const u8,
        zig_path: []const u8,
        path_env: ?[]const u8,
    ) Self {
        return .{
            .cache_allocator = cache_allocator,
            .state = state,
            .command_runner = command_runner,
            .io = io,
            .cwd = cwd,
            .zig_path = zig_path,
            .path_env = path_env,
        };
    }

    /// Exposes this probe through the ToolchainVersionProbe vtable.
    pub fn port(self: *Self) ports.ToolchainVersionProbe {
        return .{
            .ptr = self,
            .vtable = &.{ .zig_version = zigVersion },
        };
    }

    /// Current cache key for the configured zig path, PATH, and executable identity.
    pub fn currentKey(self: *const Self) u64 {
        return cacheKey(self.zig_path, self.path_env, resolveIdentity(self.io, self.cwd, self.zig_path, self.path_env));
    }

    /// Answers from the cache when the key matches; otherwise runs `zig
    /// version` (unless the request is cache-only) and caches the answer.
    /// A timeout is reported but not cached, so a slow first run is retried.
    fn zigVersion(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.ToolchainVersionRequest) ports.PortError!ports.ToolchainVersionResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = self.currentKey();
        if (try self.state.lookup(allocator, key)) |cached| return cached;
        if (request.mode == .cached_only) return .{ .status = .not_probed, .parser_version = parser_zig_version };

        const result = self.command_runner.run(allocator, .{
            .argv = &.{ self.zig_path, "version" },
            .cwd = self.cwd,
            .timeout_ms = @min(request.timeout_ms orelse probe_timeout_ms, probe_timeout_ms),
            .max_stdout_bytes = 4 * 1024,
            .max_stderr_bytes = 4 * 1024,
            .provenance = if (request.provenance.len > 0) request.provenance else "toolchain.zig_version",
        }) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            if (err != error.Timeout and err != error.RequestTimeout) try self.state.store(self.cache_allocator, key, null, @errorName(err));
            return unavailable(allocator, @errorName(err));
        };
        defer result.deinit(allocator);
        if (result.timed_out) return unavailable(allocator, "Timeout");
        const version = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (result.effectiveTerm().failed() or version.len == 0) {
            const reason = failureReason(result);
            try self.state.store(self.cache_allocator, key, null, reason);
            return unavailable(allocator, reason);
        }
        try self.state.store(self.cache_allocator, key, version, null);
        return .{
            .status = .fresh,
            .parser_version = parser_zig_version,
            .version = try allocator.dupe(u8, version),
            .owns_memory = true,
        };
    }
};

/// Seeds the cache with a version observed outside the port (the startup
/// preflight), keyed exactly as a later port lookup would be. `cwd` is the
/// working directory commands run in (the workspace root).
pub fn seed(cache_allocator: std.mem.Allocator, state: *State, io: std.Io, cwd: []const u8, zig_path: []const u8, path_env: ?[]const u8, version: []const u8) !void {
    const trimmed = std.mem.trim(u8, version, " \t\r\n");
    if (trimmed.len == 0) return;
    const key = cacheKey(zig_path, path_env, resolveIdentity(io, cwd, zig_path, path_env));
    try state.store(cache_allocator, key, trimmed, null);
}

/// Short reason for a failed `zig version` run: the first stderr line when
/// present, else the termination kind.
fn failureReason(result: ports.CommandResult) []const u8 {
    const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
    if (stderr.len > 0) {
        const line_end = std.mem.indexOfScalar(u8, stderr, '\n') orelse stderr.len;
        return stderr[0..@min(line_end, 200)];
    }
    if (!result.effectiveTerm().failed()) return "empty `zig version` output";
    return result.effectiveTerm().name();
}

/// Builds an owned unavailable result.
fn unavailable(allocator: std.mem.Allocator, reason: []const u8) ports.PortError!ports.ToolchainVersionResult {
    return .{
        .status = .unavailable,
        .parser_version = parser_zig_version,
        .unavailable_reason = try allocator.dupe(u8, reason),
        .owns_memory = true,
    };
}

/// Identity of the executable a zig path resolves to. `fingerprint` hashes
/// the resolved path, inode, size, and mtime; zero when unresolved.
pub const Identity = struct {
    resolved: bool = false,
    fingerprint: u64 = 0,
};

/// Hashes the zig path, PATH, and executable identity into one cache key.
pub fn cacheKey(zig_path: []const u8, path_env: ?[]const u8, identity: Identity) u64 {
    var hasher = std.hash.Wyhash.init(0x7a69_6761_7273);
    hasher.update(zig_path);
    hasher.update(&.{0});
    hasher.update(path_env orelse "");
    hasher.update(&.{ @intFromBool(path_env != null), @intFromBool(identity.resolved) });
    hasher.update(std.mem.asBytes(&identity.fingerprint));
    return hasher.final();
}

/// Resolves `zig_path` the way a process spawn would (a path with a separator
/// is used as is; a bare name is searched on PATH) and returns the identity
/// of the first regular file found. Symlinks are followed, so re-pointing a
/// version-manager shim changes the identity. `cwd` is the working directory
/// the command runs in: relative paths are resolved against it, because that
/// is where the spawned process looks them up. An empty `cwd` means the
/// server's own working directory.
pub fn resolveIdentity(io: std.Io, cwd: []const u8, zig_path: []const u8, path_env: ?[]const u8) Identity {
    if (zig_path.len == 0) return .{};
    if (hasSeparator(zig_path)) return statIdentity(io, cwd, zig_path);
    const search = path_env orelse return .{};
    var dirs = std.mem.tokenizeScalar(u8, search, std.fs.path.delimiter);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    while (dirs.next()) |dir| {
        const candidate = std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ dir, std.fs.path.sep, zig_path }) catch continue;
        const identity = statIdentity(io, cwd, candidate);
        if (identity.resolved) return identity;
    }
    return .{};
}

/// Stats one candidate path; returns a resolved identity only for regular
/// files. A relative `path` names a file under `cwd` (the command's working
/// directory), so it is joined with `cwd` before the stat: the server's own
/// working directory can be a different directory with a different file, or
/// no file, at that relative path.
fn statIdentity(io: std.Io, cwd: []const u8, path: []const u8) Identity {
    var joined: [std.fs.max_path_bytes]u8 = undefined;
    const target = if (cwd.len == 0 or std.fs.path.isAbsolute(path))
        path
    else
        std.fmt.bufPrint(&joined, "{s}{c}{s}", .{ cwd, std.fs.path.sep, path }) catch return .{};
    const stat = std.Io.Dir.cwd().statFile(io, target, .{}) catch return .{};
    if (stat.kind != .file) return .{};
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(target);
    hasher.update(std.mem.asBytes(&stat.inode));
    hasher.update(std.mem.asBytes(&stat.size));
    hasher.update(std.mem.asBytes(&stat.mtime.nanoseconds));
    return .{ .resolved = true, .fingerprint = hasher.final() };
}

/// True when a configured path names a location rather than a PATH lookup.
fn hasSeparator(path: []const u8) bool {
    return std.mem.indexOfScalar(u8, path, '/') != null or
        (@import("builtin").os.tag == .windows and std.mem.indexOfScalar(u8, path, '\\') != null);
}
