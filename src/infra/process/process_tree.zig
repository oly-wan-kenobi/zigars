//! Spawns a command so that everything it starts can be terminated together.
//!
//! On POSIX the child becomes the leader of a new process group (pgid == pid),
//! so signalling `-pid` reaches every descendant that stayed in that group.
//! Termination sends SIGTERM to the group, waits up to `termination_grace_ms`
//! for the leader to exit, then sends SIGKILL to the group and reaps the leader.
//! A descendant that moves itself to another process group or session (for
//! example with `setsid`) is outside the group and is not signalled.
//!
//! On Windows the child is started suspended, assigned to a Job Object created
//! with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, and then resumed, so every process
//! it creates belongs to the job. Termination calls TerminateJobObject; closing
//! the job handle when the command finishes (normally or not) also ends any
//! descendant still running. If the job cannot be created or assigned, the
//! command still runs and only the direct child is terminated.
const std = @import("std");
const builtin = @import("builtin");
const shutdown = @import("shutdown.zig");

const native_os = builtin.os.tag;
const is_windows = native_os == .windows;

/// Grace period between the polite stop request (SIGTERM to the process group)
/// and the forced kill (SIGKILL to the process group).
pub const termination_grace_ms: i64 = 2000;
/// Poll interval while waiting for the group leader to exit during the grace period.
const termination_poll_ms: i64 = 10;

/// The server's PATH, used to find a program given by bare name (`zig`,
/// `zls`, a backend), or null to leave that lookup to std. Set once at
/// startup, before any command runs, and read-only afterwards.
var executable_search_path: ?[]const u8 = null;

/// Makes `ProcessTree.spawn` find a program given by bare name in the
/// absolute entries of `path` only (see `programOnSearchPath`). Call once at
/// startup with the server's PATH; `path` must stay valid for as long as
/// commands are spawned. Null restores std's own lookup. Ignored on Windows.
pub fn setExecutableSearchPath(path: ?[]const u8) void {
    executable_search_path = path;
}

/// A spawned command plus the handle used to stop its whole process tree.
pub const ProcessTree = struct {
    child: std.process.Child,
    job: Job = .{},

    /// Spawns `options.argv` in a fresh process group (POSIX) or Job Object
    /// (Windows). The caller must eventually call `wait` or `terminate`.
    /// A program given by bare name is looked up in the absolute entries of
    /// the server's PATH only, once `setExecutableSearchPath` has been called.
    pub fn spawn(io: std.Io, options: std.process.SpawnOptions) !ProcessTree {
        var spawn_options = options;
        // Holds the program path found on PATH until the spawn has happened.
        var program_buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (try programOnSearchPath(io, &program_buffer, options)) |program| {
            // argv[0] keeps the bare name; only the file executed is pinned.
            spawn_options.exe = .{ .explicit = .{ .dir = .cwd(), .path = program } };
        }
        if (is_windows) {
            // Start suspended so the job is in place before the child can
            // create descendants of its own.
            spawn_options.start_suspended = true;
        } else {
            // pgid 0 makes the child the leader of a new group whose id is its pid.
            spawn_options.pgid = 0;
        }
        var child = try spawnChild(io, spawn_options);
        if (is_windows) {
            const job = Job.attach(&child) catch |err| {
                child.kill(io);
                return err;
            };
            return .{ .child = child, .job = job };
        }
        // Tracked until reaped, so a signal that stops the server stops the group too.
        shutdown.register(trackedGroup(&child));
        return .{ .child = child };
    }

    /// Waits for the direct child to exit and releases the tree handle.
    /// On Windows, releasing the job also ends descendants that are still
    /// running; on POSIX, descendants that outlive a normally exiting leader
    /// are left alone.
    pub fn wait(self: *ProcessTree, io: std.Io) !std.process.Child.Term {
        defer self.job.close();
        // Read the group before waiting: std clears `child.id` once it has
        // reaped the child, and a deferred `trackedGroup(&self.child)` is only
        // evaluated afterwards, so it used to unregister nothing and leave the
        // reaped pid in the shutdown registry for the rest of the server's life.
        const group = trackedGroup(&self.child);
        defer shutdown.unregister(group);
        return self.child.wait(io);
    }

    /// Returns the direct child's termination status once it has exited, or
    /// null while it still runs. Never blocks. A non-null result reaps the
    /// child and releases the tree handle exactly as `wait` does, so the tree
    /// must not be waited on again (`terminate` stays a no-op afterwards).
    pub fn pollExit(self: *ProcessTree, io: std.Io) !?std.process.Child.Term {
        if (is_windows) {
            const handle = self.child.id orelse return null;
            if (win.WaitForSingleObject(handle, 0) != win.WAIT_OBJECT_0) return null;
            // The process has exited, so this wait returns at once.
            return try self.wait(io);
        }
        if (native_os == .wasi) return try self.wait(io);
        const pid = self.child.id orelse return null;
        var status: if (builtin.link_libc) c_int else i32 = undefined;
        while (true) {
            const rc = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return null;
                    releaseReaped(io, &self.child);
                    return statusToTerm(@bitCast(status));
                },
                .INTR => continue,
                // ECHILD: the child is no longer waitable; nothing to report.
                else => {
                    releaseReaped(io, &self.child);
                    return .{ .unknown = 0 };
                },
            }
        }
    }

    /// True once the direct child has exited but has not been reaped yet.
    /// Never blocks and never reaps: the child stays a zombie, so its exit
    /// status is still there for `wait` and its pid still names this command's
    /// process group for `killGroup`.
    ///
    /// Implemented with `waitid(WNOWAIT)` on Linux only. Other systems report
    /// false, which keeps their previous behaviour (the caller waits for the
    /// output pipes to close or for the timeout).
    pub fn exitedUnreaped(self: *const ProcessTree) bool {
        if (native_os != .linux) return false;
        const linux = std.os.linux;
        const pid = self.child.id orelse return false;
        var info: linux.siginfo_t = undefined;
        // With WNOHANG the kernel leaves the struct alone while the child
        // still runs, so a zeroed si_signo means "not exited yet".
        @memset(std.mem.asBytes(&info), 0);
        while (true) {
            const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
            switch (linux.errno(rc)) {
                .SUCCESS => return std.mem.readInt(u32, std.mem.asBytes(&info)[0..4], builtin.cpu.arch.endian()) != 0,
                .INTR => continue,
                else => return false,
            }
        }
    }

    /// Sends SIGKILL to every process still in the command's process group.
    /// Meant for a command whose direct child has exited (`exitedUnreaped`)
    /// while a descendant keeps its output pipes open: call this before
    /// reaping, while the child's pid still names the group, then `wait` for
    /// the child's real exit status. A no-op on Windows (closing the job in
    /// `wait` ends the descendants there) and once the child has been reaped.
    pub fn killGroup(self: *ProcessTree) void {
        if (is_windows or native_os == .wasi) return;
        const pid = self.child.id orelse return;
        signalGroup(pid, .KILL);
    }

    /// Stops the whole process tree and reaps the direct child. Idempotent and
    /// uncancelable; afterwards the child's pipes are closed.
    pub fn terminate(self: *ProcessTree, io: std.Io) void {
        if (is_windows) {
            self.job.terminate();
            self.child.kill(io);
            self.job.close();
            return;
        }
        if (native_os == .wasi) {
            self.child.kill(io);
            return;
        }
        terminatePosix(io, &self.child);
    }
};

/// For a program given by bare name (no `/` in argv[0], default `exe`),
/// returns the path of the first executable regular file of that name in an
/// absolute entry of the server's PATH, the way std's own PATH search picks
/// one. Returns null when no lookup is needed (a path, a non-default `exe`,
/// Windows, or no search path set) and `error.FileNotFound` when no absolute
/// entry holds the program.
///
/// std searches the server's PATH in the forked child after it has changed to
/// the command's working directory, which zigars always sets to the
/// workspace. A relative entry (`bin`, `.`, `node_modules/.bin`) therefore
/// named a directory inside the workspace, so a planted `bin/zig` ran in place
/// of the configured toolchain. Relative entries are skipped here instead.
fn programOnSearchPath(io: std.Io, buffer: []u8, options: std.process.SpawnOptions) error{FileNotFound}!?[]const u8 {
    if (comptime is_windows or native_os == .wasi) return null;
    const search_path = executable_search_path orelse return null;
    switch (options.exe) {
        .detect, .search => {},
        else => return null,
    }
    if (options.argv.len == 0) return null;
    const name = options.argv[0];
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return null;
    var entries = std.mem.tokenizeScalar(u8, search_path, ':');
    while (entries.next()) |dir| {
        if (dir[0] != '/') continue;
        const candidate = std.fmt.bufPrint(buffer, "{s}/{s}", .{ dir, name }) catch continue;
        if (isExecutableFile(io, candidate)) return candidate;
    }
    return error.FileNotFound;
}

/// True when `path` (absolute) is a regular file, after following symlinks,
/// that this process may execute: the candidates std's PATH search would not
/// skip with AccessDenied or FileNotFound.
fn isExecutableFile(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    std.Io.Dir.accessAbsolute(io, path, .{ .execute = true }) catch return false;
    return true;
}

/// Spawns a child without leaking anything when the spawn fails.
///
/// Zig 0.17.1's fork-based `std.process.spawn` (`processSpawnPosix` in
/// `std/Io/Threaded.zig`) reports an exec failure in the child (missing or
/// non-executable program, unusable cwd) by returning the error straight away.
/// It neither closes the parent ends of the stdio pipes it created nor reaps
/// the forked child, so every failed spawn used to cost a long-lived server
/// one zombie and one descriptor per piped stream. On Linux this function
/// therefore:
///
/// - creates the stdio pipes itself and hands std the child ends as plain
///   files, so both ends are closed here on every failure path, and
/// - runs the spawn on a short-lived helper thread that, when the spawn fails,
///   reaps the child it forked. `__WNOTHREAD` restricts that wait to children
///   of the helper thread, so it cannot take the exit status of any other
///   command the server is running.
///
/// Other systems use `std.process.spawn` unchanged: Darwin spawns with
/// `posix_spawn` and Windows with `CreateProcess`, neither of which forks
/// before the failure is known.
pub fn spawnChild(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    if (native_os != .linux or builtin.single_threaded) return std.process.spawn(io, options);

    var pipes: StdioPipes = .{};
    errdefer pipes.closeAll();
    var owned = options;
    if (options.stdin == .pipe) {
        pipes.stdin = try makePipe();
        owned.stdin = .{ .file = pipeFile(pipes.stdin.?[0]) };
    }
    if (options.stdout == .pipe) {
        pipes.stdout = try makePipe();
        owned.stdout = .{ .file = pipeFile(pipes.stdout.?[1]) };
    }
    if (options.stderr == .pipe) {
        pipes.stderr = try makePipe();
        owned.stderr = .{ .file = pipeFile(pipes.stderr.?[1]) };
    }

    var child = try spawnReapingFailedFork(io, owned);
    // The child holds its own copies now; keep only the parent ends.
    if (pipes.stdin) |pipe| {
        closeFd(pipe[0]);
        child.stdin = pipeFile(pipe[1]);
    }
    if (pipes.stdout) |pipe| {
        closeFd(pipe[1]);
        child.stdout = pipeFile(pipe[0]);
    }
    if (pipes.stderr) |pipe| {
        closeFd(pipe[1]);
        child.stderr = pipeFile(pipe[0]);
    }
    return child;
}

/// The stdio pipes `spawnChild` owns while a spawn is in flight, as
/// `{ read end, write end }` pairs.
const StdioPipes = struct {
    stdin: ?[2]std.posix.fd_t = null,
    stdout: ?[2]std.posix.fd_t = null,
    stderr: ?[2]std.posix.fd_t = null,

    fn closeAll(self: StdioPipes) void {
        for ([_]?[2]std.posix.fd_t{ self.stdin, self.stdout, self.stderr }) |maybe_pipe| {
            const pipe = maybe_pipe orelse continue;
            closeFd(pipe[0]);
            closeFd(pipe[1]);
        }
    }
};

/// Creates a close-on-exec pipe, as std does for `.pipe` stdio: the child
/// keeps its end only through the dup2 onto fd 0/1/2, and no other command
/// spawned concurrently inherits either end.
fn makePipe() std.process.SpawnError![2]std.posix.fd_t {
    const linux = std.os.linux;
    var fds: [2]std.posix.fd_t = undefined;
    return switch (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true }))) {
        .SUCCESS => fds,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        else => error.SystemResources,
    };
}

fn pipeFile(fd: std.posix.fd_t) std.Io.File {
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

fn closeFd(fd: std.posix.fd_t) void {
    _ = std.os.linux.close(fd);
}

/// One spawn handed to the helper thread.
const SpawnJob = struct {
    io: std.Io,
    options: std.process.SpawnOptions,
    result: std.process.SpawnError!std.process.Child = error.Unexpected,

    fn run(job: *SpawnJob) void {
        job.result = std.process.spawn(job.io, job.options);
        if (job.result) |_| {} else |_| reapOwnChildren();
    }
};

/// Runs `std.process.spawn` on a helper thread so a failed spawn can reap the
/// child it forked (see `spawnChild`). A successfully spawned child is
/// unaffected by the helper exiting: Linux re-parents it within the thread
/// group, and the caller waits for it by pid as usual. When no thread can be
/// started the spawn runs on the calling thread, without the reaping.
fn spawnReapingFailedFork(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    var job: SpawnJob = .{ .io = io, .options = options };
    const thread = std.Thread.spawn(.{}, SpawnJob.run, .{&job}) catch return std.process.spawn(io, options);
    thread.join();
    return job.result;
}

/// Linux `__WNOTHREAD`: wait only for children of the calling thread.
const wait_no_thread: u32 = 0x20000000;

/// Reaps every child forked by the calling thread. Only called on the spawn
/// helper thread after a failed spawn, where that is at most the one child
/// whose exec failed; it has already reported its error and is exiting, so
/// the wait is short. ECHILD means the failure happened before the fork.
fn reapOwnChildren() void {
    const linux = std.os.linux;
    var status: i32 = undefined;
    while (true) {
        switch (linux.errno(linux.waitpid(-1, &status, wait_no_thread))) {
            .SUCCESS, .INTR => continue,
            else => return,
        }
    }
}

/// SIGTERM the group, give the leader `termination_grace_ms` to exit, SIGKILL
/// the group, then reap the leader. The group is always signalled before the
/// leader is reaped, so its id still names this command's group.
fn terminatePosix(io: std.Io, child: *std.process.Child) void {
    const pid = child.id orelse return;
    signalGroup(pid, .TERM);

    const started = monotonicMs(io);
    var reaped = false;
    while (true) {
        if (reap(pid, false)) {
            reaped = true;
            break;
        }
        if (monotonicMs(io) - started >= termination_grace_ms) break;
        io.sleep(std.Io.Duration.fromMilliseconds(termination_poll_ms), .awake) catch break;
    }

    // Kill whatever is left: the leader if it ignored SIGTERM, and any
    // descendant still in the group even when the leader already exited.
    signalGroup(pid, .KILL);
    if (!reaped) _ = reap(pid, true);
    releaseReaped(io, child);
}

/// Sends `sig` to every process in the group led by `pid`. A group that is
/// already empty (ESRCH) is not an error.
fn signalGroup(pid: std.posix.pid_t, sig: std.posix.SIG) void {
    while (true) switch (std.posix.errno(std.posix.system.kill(-pid, sig))) {
        .INTR => continue,
        else => return,
    };
}

/// Reaps `pid` with waitpid. Returns true once the child has been reaped (or
/// is no longer waitable); with `block == false` returns false while it runs.
fn reap(pid: std.posix.pid_t, comptime block: bool) bool {
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    const flags = if (block) 0 else std.posix.W.NOHANG;
    while (true) {
        const rc = std.posix.system.waitpid(pid, &status, flags);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return block or rc != 0,
            .INTR => continue,
            // ECHILD: nothing left to wait for.
            else => return true,
        }
    }
}

/// Decodes a waitpid status the way std does for `Child.wait`.
fn statusToTerm(status: u32) std.process.Child.Term {
    const W = std.posix.W;
    if (W.IFEXITED(status)) return .{ .exited = W.EXITSTATUS(status) };
    if (W.IFSIGNALED(status)) return .{ .signal = W.TERMSIG(status) };
    if (W.IFSTOPPED(status)) return .{ .stopped = W.STOPSIG(status) };
    return .{ .unknown = status };
}

/// Mirrors the bookkeeping std performs after reaping: closes the child's
/// pipe ends and marks it as no longer running.
fn releaseReaped(io: std.Io, child: *std.process.Child) void {
    shutdown.unregister(trackedGroup(child));
    if (child.stdin) |file| file.close(io);
    if (child.stdout) |file| file.close(io);
    if (child.stderr) |file| file.close(io);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    child.id = null;
}

/// The process-group id `shutdown` tracks for `child`: its pid on POSIX, 0
/// (nothing tracked) on other targets or once it has been reaped.
fn trackedGroup(child: *const std.process.Child) if (shutdown.supported) std.posix.pid_t else i32 {
    if (comptime !shutdown.supported) return 0;
    return child.id orelse 0;
}

fn monotonicMs(io: std.Io) i64 {
    const ns: i128 = @intCast(std.Io.Clock.now(.awake, io).nanoseconds);
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

/// Windows Job Object owning a command's process tree; a no-op elsewhere.
pub const Job = struct {
    handle: if (is_windows) ?std.os.windows.HANDLE else void = if (is_windows) null else {},

    /// Creates a kill-on-close job, assigns the suspended child to it, and
    /// resumes the child. Job setup failures degrade to "no job"; only a
    /// failure to resume the child is reported, since it could never run.
    fn attach(child: *std.process.Child) !Job {
        if (!is_windows) return .{};
        var job: Job = .{ .handle = win.createKillOnCloseJob() };
        if (job.handle) |handle| {
            if (win.AssignProcessToJobObject(handle, child.id.?) == 0) job.close();
        }
        var previous_suspend_count: std.os.windows.ULONG = 0;
        if (std.os.windows.ntdll.NtResumeThread(child.thread_handle, &previous_suspend_count) != .SUCCESS) {
            job.close();
            return error.Unexpected;
        }
        return job;
    }

    /// Terminates every process in the job.
    fn terminate(self: *Job) void {
        if (!is_windows) return;
        if (self.handle) |handle| _ = win.TerminateJobObject(handle, 1);
    }

    /// Closes the job handle; with KILL_ON_JOB_CLOSE this ends any process
    /// still in the job. Idempotent.
    fn close(self: *Job) void {
        if (!is_windows) return;
        if (self.handle) |handle| {
            _ = win.CloseHandle(handle);
            self.handle = null;
        }
    }
};

/// Minimal kernel32 Job Object bindings (not exposed by std).
const win = struct {
    const HANDLE = std.os.windows.HANDLE;

    const WAIT_OBJECT_0: u32 = 0;

    const JobObjectExtendedLimitInformation: c_int = 9;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x00002000;

    const IO_COUNTERS = extern struct {
        ReadOperationCount: u64 = 0,
        WriteOperationCount: u64 = 0,
        OtherOperationCount: u64 = 0,
        ReadTransferCount: u64 = 0,
        WriteTransferCount: u64 = 0,
        OtherTransferCount: u64 = 0,
    };

    const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
        PerProcessUserTimeLimit: i64 = 0,
        PerJobUserTimeLimit: i64 = 0,
        LimitFlags: u32 = 0,
        MinimumWorkingSetSize: usize = 0,
        MaximumWorkingSetSize: usize = 0,
        ActiveProcessLimit: u32 = 0,
        Affinity: usize = 0,
        PriorityClass: u32 = 0,
        SchedulingClass: u32 = 0,
    };

    const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
        BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION = .{},
        IoInfo: IO_COUNTERS = .{},
        ProcessMemoryLimit: usize = 0,
        JobMemoryLimit: usize = 0,
        PeakProcessMemoryUsed: usize = 0,
        PeakJobMemoryUsed: usize = 0,
    };

    comptime {
        // Documented Win32 sizes; a mismatch would make SetInformationJobObject fail.
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION) == 144);
        if (@sizeOf(usize) == 4) std.debug.assert(@sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION) == 112);
    }

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: c_int, info: *anyopaque, length: u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(job: HANDLE, exit_code: c_uint) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(handle: HANDLE, milliseconds: u32) callconv(.winapi) u32;

    /// Returns a new anonymous job with KILL_ON_JOB_CLOSE, or null on failure.
    fn createKillOnCloseJob() ?HANDLE {
        const job = CreateJobObjectW(null, null) orelse return null;
        var info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (SetInformationJobObject(job, JobObjectExtendedLimitInformation, @ptrCast(&info), @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == 0) {
            _ = CloseHandle(job);
            return null;
        }
        return job;
    }
};
