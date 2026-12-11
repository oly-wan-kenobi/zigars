//! ToolchainEnv port implementation that answers Zig toolchain settings
//! (`std_dir`, `lib_dir`, `version`, ...) from a cached snapshot of `zig env`
//! output. This is the only place the `zig env` snapshot is taken; callers get
//! a stable port interface regardless of Zig version differences in the output
//! format.
//!
//! The port's `get` never starts a process: the docs tools that call it are
//! advertised read-only and must spawn nothing. The snapshot is taken by
//! `refresh`, which runs `zig env`. Bootstrap calls it once at startup, and
//! `SnapshotKeeper` re-takes it after a command when the configured Zig has
//! changed, so only tools that are declared to run processes ever start it.
//!
//! The snapshot is keyed exactly like the `zig version` cache (configured zig
//! path, PATH handed to managed commands, and the resolved executable's
//! identity; see version_cache.zig). When the key no longer matches, `get`
//! answers `error.Unavailable` instead of serving another toolchain's paths.

const std = @import("std");

const ports = @import("../../app/ports.zig");
const command = @import("../process/command.zig");
const version_cache = @import("version_cache.zig");

/// Upper bound for one `zig env` run; the answer is instant unless the
/// toolchain is broken.
pub const refresh_timeout_ms: i64 = 5_000;

/// How many `zig env` runs may time out for one toolchain before the snapshot
/// is treated as failed. One retry covers a slow cold start; more would add
/// the timeout to every command when the configured Zig hangs.
pub const max_timed_out_runs: u8 = 2;

/// Process-wide `zig env` snapshot owned by bootstrap runtime state.
pub const Cache = struct {
    mutex: std.atomic.Mutex = .unlocked,
    entry: ?Entry = null,
    /// Number of finished `zig env` runs that replaced the entry.
    refreshes: usize = 0,
    /// Number of lookups answered from a matching entry.
    hits: usize = 0,

    /// One snapshot; `output` is owned by the cache allocator and null when
    /// `zig env` failed or timed out for this key.
    const Entry = struct {
        key: u64,
        output: ?[]u8 = null,
        /// Runs that timed out for this key; zero for a finished run.
        timed_out_runs: u8 = 0,
    };

    /// Releases the snapshot and resets counters.
    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        if (self.entry) |entry| {
            if (entry.output) |output| allocator.free(output);
        }
        self.* = .{};
    }

    /// Replaces the snapshot with `output` (copied; null records a failed
    /// run, which is not retried until the key changes) for `key`. On
    /// allocation failure the old snapshot stays.
    pub fn store(self: *Cache, allocator: std.mem.Allocator, key: u64, output: ?[]const u8) !void {
        const owned = if (output) |bytes| try allocator.dupe(u8, bytes) else null;
        self.lock();
        defer self.unlock();
        if (self.entry) |old| {
            if (old.output) |bytes| allocator.free(bytes);
        }
        self.entry = .{ .key = key, .output = owned };
        self.refreshes += 1;
    }

    /// Records that a `zig env` run for `key` timed out.
    pub fn noteTimeout(self: *Cache, allocator: std.mem.Allocator, key: u64) void {
        self.lock();
        defer self.unlock();
        if (self.entry) |*entry| {
            if (entry.key == key and entry.output == null and entry.timed_out_runs > 0) {
                entry.timed_out_runs +|= 1;
                return;
            }
            if (entry.output) |bytes| allocator.free(bytes);
        }
        self.entry = .{ .key = key, .timed_out_runs = 1 };
    }

    /// True when no further `zig env` run is wanted for `key`: a snapshot or
    /// a failure is recorded for it, or its runs timed out too often.
    pub fn settled(self: *Cache, key: u64) bool {
        self.lock();
        defer self.unlock();
        const entry = self.entry orelse return false;
        if (entry.key != key) return false;
        return entry.output != null or entry.timed_out_runs == 0 or entry.timed_out_runs >= max_timed_out_runs;
    }

    /// Copies the value of `field` from the snapshot for `key`.
    /// `error.Unavailable`: no successful snapshot for `key`.
    /// `error.NotFound`: the snapshot has no such field.
    pub fn value(self: *Cache, allocator: std.mem.Allocator, key: u64, field: []const u8) ports.PortError![]u8 {
        self.lock();
        defer self.unlock();
        const entry = self.entry orelse return error.Unavailable;
        if (entry.key != key) return error.Unavailable;
        const output = entry.output orelse return error.Unavailable;
        const decoded = fieldValueAlloc(allocator, output, field) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // `zig env` printed a string this parser cannot read.
            error.InvalidLiteral => error.Unavailable,
        };
        const copy = decoded orelse return error.NotFound;
        self.hits += 1;
        return copy;
    }

    /// Acquires the short internal spin lock.
    fn lock(self: *Cache) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    /// Releases the internal spin lock.
    fn unlock(self: *Cache) void {
        self.mutex.unlock();
    }
};

/// Finds `.field = "value"` in ZON-like `zig env` output and returns the
/// text between the quotes as written, escape sequences included (see
/// `fieldValueAlloc` for the decoded value), or null when the field is absent
/// or its string never ends. An escaped quote (`\"`) does not end the string.
pub fn fieldValue(output: []const u8, field: []const u8) ?[]const u8 {
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, output, search_from, field)) |at| {
        search_from = at + field.len;
        if (at == 0 or output[at - 1] != '.') continue;
        // The dot must start the field: `.a = ".version = "` is not a match.
        if (at >= 2 and !isFieldBoundary(output[at - 2])) continue;
        const rest = output[at + field.len ..];
        const opening = " = \"";
        if (!std.mem.startsWith(u8, rest, opening)) continue;
        const start = at + field.len + opening.len;
        const end = closingQuote(output, start) orelse return null;
        return output[start..end];
    }
    return null;
}

/// The value of `field` with its ZON string escapes decoded, so a Windows
/// path that `zig env` prints as `"C:\\zig\\lib"` reads as `C:\zig\lib`.
/// Caller owns the result; null when the field is absent.
/// error.InvalidLiteral for a malformed escape sequence.
pub fn fieldValueAlloc(allocator: std.mem.Allocator, output: []const u8, field: []const u8) error{ OutOfMemory, InvalidLiteral }!?[]u8 {
    const raw = fieldValue(output, field) orelse return null;
    // `raw` lies inside `output`, directly between its two quotes.
    const start = @intFromPtr(raw.ptr) - @intFromPtr(output.ptr);
    return try std.zig.string_literal.parseAlloc(allocator, output[start - 1 .. start + raw.len + 1]);
}

/// Index of the quote that ends the string literal whose contents start at
/// `start`, skipping escaped bytes. Null when the line or output ends first.
fn closingQuote(output: []const u8, start: usize) ?usize {
    var i = start;
    while (i < output.len) : (i += 1) {
        switch (output[i]) {
            '"' => return i,
            '\n' => return null,
            '\\' => i += 1,
            else => {},
        }
    }
    return null;
}

/// True for the bytes that may precede a field's leading dot.
fn isFieldBoundary(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', '\r', '{', ',' => true,
        else => false,
    };
}

/// ToolchainEnv port backed by the cached `zig env` snapshot.
/// Returned values are caller-owned when the port reports `owns_value`.
pub const Env = struct {
    io: std.Io,
    cwd: []const u8,
    zig_path: []const u8,
    timeout_ms: i64,
    /// Borrowed child environment for `zig env`; null inherits the server environment.
    environ_map: ?*const std.process.Environ.Map = null,
    /// Shared snapshot and what keys it; null means no snapshot is available
    /// and every lookup answers `error.Unavailable`.
    cache: ?CacheHandle = null,

    const Self = @This();

    /// The shared snapshot, the allocator that owns it, and the PATH managed
    /// commands resolve a bare `zig` against (part of the cache key).
    pub const CacheHandle = struct {
        state: *Cache,
        allocator: std.mem.Allocator,
        path_env: ?[]const u8 = null,
    };

    /// Stores borrowed paths and timeout defaults used for each env lookup.
    /// All slices must outlive this struct; no copies are made.
    pub fn init(io: std.Io, cwd: []const u8, zig_path: []const u8, timeout_ms: i64, environ_map: ?*const std.process.Environ.Map) Self {
        return .{
            .io = io,
            .cwd = cwd,
            .zig_path = zig_path,
            .timeout_ms = timeout_ms,
            .environ_map = environ_map,
        };
    }

    /// Like `init`, answering from (and refreshing) the shared snapshot.
    pub fn initCached(io: std.Io, cwd: []const u8, zig_path: []const u8, timeout_ms: i64, environ_map: ?*const std.process.Environ.Map, cache: CacheHandle) Self {
        var self = init(io, cwd, zig_path, timeout_ms, environ_map);
        self.cache = cache;
        return self;
    }

    /// Exposes this adapter through the ToolchainEnv vtable.
    pub fn port(self: *Self) ports.ToolchainEnv {
        return .{
            .ptr = self,
            .vtable = &.{
                .get = get,
            },
        };
    }

    /// Cache key for the configured zig path, PATH, and executable identity;
    /// the same key the `zig version` cache uses.
    pub fn currentKey(self: *const Self) u64 {
        const path_env = if (self.cache) |cache| cache.path_env else null;
        return version_cache.cacheKey(self.zig_path, path_env, version_cache.resolveIdentity(self.io, self.cwd, self.zig_path, path_env));
    }

    /// Runs `zig env` now and replaces the snapshot for the current key; a
    /// failed run is recorded too, so it is not retried until the key changes.
    /// This is the only function here that starts a process: call it at
    /// startup or on the path of a tool that is declared to run processes,
    /// never on the path of a read-only tool. `scratch` holds the command
    /// output while it is copied. No-op without a cache.
    pub fn refresh(self: *const Self, scratch: std.mem.Allocator) void {
        const cache = self.cache orelse return;
        const key = self.currentKey();
        var result = command.runWithOutputLimitCancellableEnv(scratch, self.io, self.cwd, &.{ self.zig_path, "env" }, @min(self.timeout_ms, refresh_timeout_ms), command.output_limit, command.output_limit, null, self.environ_map) catch |err| {
            switch (err) {
                error.OutOfMemory => {},
                error.Timeout => cache.state.noteTimeout(cache.allocator, key),
                else => cache.state.store(cache.allocator, key, null) catch {},
            }
            return;
        };
        defer result.deinit(scratch);
        cache.state.store(cache.allocator, key, if (result.succeeded() and result.stdout.len > 0) result.stdout else null) catch {};
    }

    /// Runs `refresh` only when the snapshot does not cover the current key
    /// (first use, or the configured Zig changed). Costs a few `stat` calls
    /// when it does.
    pub fn ensureFresh(self: *const Self, scratch: std.mem.Allocator) void {
        const cache = self.cache orelse return;
        if (cache.state.settled(self.currentKey())) return;
        self.refresh(scratch);
    }

    /// Answers `request.key` from the snapshot of the current toolchain and
    /// returns a caller-owned copy of the quoted value (`owns_value = true`).
    /// Starts no process. `error.Unavailable` when there is no snapshot for
    /// the current toolchain (not taken yet, failed, or the configured Zig
    /// changed since); `error.NotFound` when the key is absent from it.
    /// The result must be freed via `deinit` when `owns_value` is set.
    fn get(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.ToolchainEnvRequest) ports.PortError!ports.ToolchainEnvValue {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const cache = self.cache orelse return error.Unavailable;
        return .{
            .value = try cache.state.value(allocator, self.currentKey(), request.key),
            .owns_value = true,
        };
    }
};

/// CommandRunner decorator that keeps the `zig env` snapshot current: after
/// each command it calls `Env.ensureFresh`. Commands only run on behalf of
/// tools that are declared to run processes, so this is where a snapshot that
/// went stale (the configured Zig was replaced or re-pointed during the
/// session) is taken again; read-only tools never take it themselves.
pub const SnapshotKeeper = struct {
    inner: ports.CommandRunner,
    env: *const Env,

    /// Exposes the decorated runner through the CommandRunner vtable.
    pub fn port(self: *SnapshotKeeper) ports.CommandRunner {
        return .{ .ptr = self, .vtable = &.{ .run = run } };
    }

    /// Runs the command through the inner runner, then refreshes the snapshot
    /// if it no longer matches the configured Zig.
    fn run(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.CommandRequest) ports.PortError!ports.CommandResult {
        const self: *SnapshotKeeper = @ptrCast(@alignCast(ptr));
        defer self.env.ensureFresh(allocator);
        return self.inner.run(allocator, request);
    }
};
