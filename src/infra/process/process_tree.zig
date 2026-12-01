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

const native_os = builtin.os.tag;
const is_windows = native_os == .windows;

/// Grace period between the polite stop request (SIGTERM to the process group)
/// and the forced kill (SIGKILL to the process group).
pub const termination_grace_ms: i64 = 2000;
/// Poll interval while waiting for the group leader to exit during the grace period.
const termination_poll_ms: i64 = 10;

/// A spawned command plus the handle used to stop its whole process tree.
pub const ProcessTree = struct {
    child: std.process.Child,
    job: Job = .{},

    /// Spawns `options.argv` in a fresh process group (POSIX) or Job Object
    /// (Windows). The caller must eventually call `wait` or `terminate`.
    pub fn spawn(io: std.Io, options: std.process.SpawnOptions) !ProcessTree {
        var spawn_options = options;
        if (is_windows) {
            // Start suspended so the job is in place before the child can
            // create descendants of its own.
            spawn_options.start_suspended = true;
        } else {
            // pgid 0 makes the child the leader of a new group whose id is its pid.
            spawn_options.pgid = 0;
        }
        var child = try std.process.spawn(io, spawn_options);
        if (is_windows) {
            const job = Job.attach(&child) catch |err| {
                child.kill(io);
                return err;
            };
            return .{ .child = child, .job = job };
        }
        return .{ .child = child };
    }

    /// Waits for the direct child to exit and releases the tree handle.
    /// On Windows, releasing the job also ends descendants that are still
    /// running; on POSIX, descendants that outlive a normally exiting leader
    /// are left alone.
    pub fn wait(self: *ProcessTree, io: std.Io) !std.process.Child.Term {
        defer self.job.close();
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
    if (child.stdin) |file| file.close(io);
    if (child.stdout) |file| file.close(io);
    if (child.stderr) |file| file.close(io);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    child.id = null;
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
