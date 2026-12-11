//! Stops every live child process tree when the server itself is told to stop.
//!
//! `process_tree.ProcessTree` registers the process group of each command it
//! spawns here and removes it once the group leader has been reaped. On POSIX,
//! `installSignalHandlers` makes SIGTERM, SIGINT, and SIGHUP (each only while it
//! still has its default disposition) wake a watcher thread instead of ending
//! the process at once. The watcher sends SIGTERM to every registered group,
//! waits up to the grace period for their owners to reap them, sends SIGKILL to
//! whatever is left, runs the caller's `before_exit` hook (the HTTP token-file
//! cleanup), restores the signal's default action, and re-raises it, so the
//! server still ends with the status the signal asks for (128 + signal in a
//! shell). A second signal during the grace period skips the rest of the wait.
//!
//! The signal handler itself only writes one byte to a non-blocking pipe, which
//! is async-signal-safe; everything else runs on the watcher thread. A server
//! that is killed (SIGKILL) or crashes cannot run any of this, and its children
//! are then left to their own stdin/stdout handling.
//!
//! On Windows nothing is registered: each command runs in a Job Object that the
//! system ends together with the server (see process_tree.zig).
const std = @import("std");
const builtin = @import("builtin");

const native_os = builtin.os.tag;
/// True on targets with POSIX process groups and signals.
pub const supported = native_os != .windows and native_os != .wasi and std.posix.Sigaction != void;

const Pid = if (supported) std.posix.pid_t else i32;
const Fd = if (supported) std.posix.fd_t else i32;

/// Process groups tracked at once. Further groups are not tracked (and so not
/// stopped by a signal) until a slot frees up.
pub const max_live_trees: usize = 256;
/// Default wait between SIGTERM and SIGKILL, matching `process_tree`.
pub const default_grace_ms: i64 = 2000;
/// Poll interval of the grace wait.
const poll_ms: i32 = 10;

/// Who reaps a registered group leader.
pub const Reaper = enum {
    /// A thread waits on the leader and unregisters it when it exits, so the
    /// signal path gives it the grace period.
    owner_waits,
    /// Nobody waits on the leader (the long-lived ZLS session), so the signal
    /// path does not wait for it before the forced kill.
    unattended,
};

/// One slot per tracked group: 0 when free, the leader pid when its owner
/// waits on it, and the negated pid when it is unattended.
var live: [max_live_trees]std.atomic.Value(Pid) = @splat(.init(0));
/// Set once a stop has begun; groups registered afterwards are killed at once.
var stopping: std.atomic.Value(bool) = .init(false);
/// Groups registered since the process started; never decreases.
var registered_total: std.atomic.Value(u64) = .init(0);
/// Groups that found every slot taken and so are not tracked; never decreases.
var dropped_total: std.atomic.Value(u64) = .init(0);
/// Set once the "registry full" warning has been written.
var dropped_reported: std.atomic.Value(bool) = .init(false);

/// Records the process group led by `pid` (a child spawned with `pgid = 0`).
/// If a stop has already begun the group is killed immediately, so a command
/// started while the server is going down cannot outlive it. When all
/// `max_live_trees` slots are taken the group is not tracked; the first time
/// that happens a warning goes to stderr, and `droppedTotal` counts them.
pub fn register(pid: Pid) void {
    if (comptime !supported) return;
    if (pid <= 0) return;
    _ = registered_total.fetchAdd(1, .seq_cst);
    const tracked = for (&live) |*slot| {
        if (slot.cmpxchgStrong(0, pid, .seq_cst, .seq_cst) == null) break true;
    } else false;
    if (!tracked) reportDropped();
    if (stopping.load(.seq_cst)) signalGroup(pid, .KILL);
}

/// Counts a group the full registry could not take and warns once.
fn reportDropped() void {
    _ = dropped_total.fetchAdd(1, .seq_cst);
    if (dropped_reported.swap(true, .seq_cst)) return;
    if (builtin.is_test) return;
    const message = "zigars: WARNING: " ++ std.fmt.comptimePrint("{d}", .{max_live_trees}) ++
        " child process groups are tracked already, so a newly started command is not stopped if a signal stops the server (until a tracked command finishes). Reported once.\n";
    writeAll(2, message);
}

/// Marks a registered group as one nobody waits on (see `Reaper.unattended`).
pub fn setReaper(pid: Pid, reaper: Reaper) void {
    if (comptime !supported) return;
    if (pid <= 0) return;
    const wanted: Pid = if (reaper == .unattended) -pid else pid;
    for (&live) |*slot| {
        const current = slot.load(.seq_cst);
        if (current != pid and current != -pid) continue;
        _ = slot.cmpxchgStrong(current, wanted, .seq_cst, .seq_cst);
        return;
    }
}

/// Forgets the group led by `pid`. Call once the leader has been reaped.
pub fn unregister(pid: Pid) void {
    if (comptime !supported) return;
    if (pid <= 0) return;
    for (&live) |*slot| {
        const current = slot.load(.seq_cst);
        if (current != pid and current != -pid) continue;
        if (slot.cmpxchgStrong(current, 0, .seq_cst, .seq_cst) == null) return;
    }
}

/// Number of groups currently registered.
pub fn liveCount() usize {
    var count: usize = 0;
    for (&live) |*slot| {
        if (slot.load(.seq_cst) != 0) count += 1;
    }
    return count;
}

/// Number of process groups that were not tracked because every slot was
/// taken. Only ever grows.
pub fn droppedTotal() u64 {
    return dropped_total.load(.seq_cst);
}

/// Number of process groups registered since the process started (every
/// command spawned through `process_tree`). Only ever grows, so a test can
/// compare two readings to see whether the code between them started a
/// process.
pub fn registeredTotal() u64 {
    return registered_total.load(.seq_cst);
}

/// True once `terminateAll` has run (until `resetForTest`).
pub fn isStopping() bool {
    return stopping.load(.seq_cst);
}

/// Stops every registered process group: SIGTERM to each, up to `grace_ms`
/// for the owners that wait on their leaders to reap them, then SIGKILL to
/// each. `wake_fd`, when given, is polled during the wait and ends it early
/// once readable (a second signal). Runs in normal (non-handler) context and
/// uses only kill and poll.
pub fn terminateAll(grace_ms: i64, wake_fd: ?Fd) void {
    if (comptime !supported) return;
    stopping.store(true, .seq_cst);
    var pids: [max_live_trees]Pid = undefined;
    var count: usize = 0;
    for (&live) |*slot| {
        const value = slot.load(.seq_cst);
        if (value == 0) continue;
        pids[count] = if (value < 0) -value else value;
        count += 1;
    }
    for (pids[0..count]) |pid| signalGroup(pid, .TERM);

    var waited_ms: i64 = 0;
    while (waited_ms < grace_ms and anyOwnerWaited()) : (waited_ms += poll_ms) {
        if (pause(wake_fd)) break;
    }
    // Whatever is left: leaders that ignored SIGTERM, unattended groups, and
    // descendants that outlived a leader that already exited.
    for (pids[0..count]) |pid| signalGroup(pid, .KILL);
}

/// True while a group whose owner waits on it is still registered.
fn anyOwnerWaited() bool {
    for (&live) |*slot| {
        if (slot.load(.seq_cst) > 0) return true;
    }
    return false;
}

/// Sleeps one poll interval; returns true when `wake_fd` became readable.
fn pause(wake_fd: ?Fd) bool {
    if (comptime !supported) return false;
    if (wake_fd) |fd| {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, poll_ms) catch return false;
        return ready > 0;
    }
    var none: [0]std.posix.pollfd = .{};
    _ = std.posix.poll(&none, poll_ms) catch {};
    return false;
}

/// Sends `sig` to every process in the group led by `pid`; a group that is
/// already gone is not an error.
fn signalGroup(pid: Pid, sig: std.posix.SIG) void {
    if (comptime !supported) return;
    while (true) switch (std.posix.errno(std.posix.system.kill(-pid, sig))) {
        .INTR => continue,
        else => return,
    };
}

/// What the watcher does around the stop.
pub const Options = struct {
    /// Wait between SIGTERM and SIGKILL for the child process groups.
    grace_ms: i64 = default_grace_ms,
    /// Runs on the watcher thread after the children are stopped and before
    /// the signal is re-raised.
    before_exit: ?*const fn () void = null,
    /// Replaces the final "restore the default action and re-raise" step.
    /// Tests use it to observe the stop without ending the test process.
    finish: ?*const fn (sig: std.posix.SIG) void = null,
};

const handled_signals = if (supported) [_]std.posix.SIG{ .TERM, .INT, .HUP } else [_]u8{};

const Installed = struct {
    options: Options = .{},
    /// Pipe the handler writes the signal number to and the watcher reads.
    pipe: [2]Fd = .{ -1, -1 },
    replaced: [handled_signals.len]bool = @splat(false),
    previous: if (supported) [handled_signals.len]std.posix.Sigaction else void = undefined,
    watcher: ?std.Thread = null,
};

var installed: ?Installed = null;
/// Write end of the wake pipe, read by the handler; -1 when not installed.
var handler_fd: std.atomic.Value(Fd) = .init(-1);

/// Why `installSignalHandlers` did nothing.
pub const InstallError = error{ AlreadyInstalled, PipeUnavailable, ThreadUnavailable };

/// Installs the stop-on-signal handlers and starts the watcher thread. A
/// signal keeps any disposition other than the default, so a server started
/// with SIGINT ignored still ignores Ctrl-C. A no-op on targets without
/// POSIX signals. Call once, early in startup.
pub fn installSignalHandlers(options: Options) InstallError!void {
    if (comptime !supported) return;
    if (installed != null) return error.AlreadyInstalled;
    const pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch return error.PipeUnavailable;
    installed = .{ .options = options, .pipe = pipe };
    const state = &installed.?;
    state.watcher = std.Thread.spawn(.{}, watch, .{}) catch {
        closeFd(pipe[0]);
        closeFd(pipe[1]);
        installed = null;
        return error.ThreadUnavailable;
    };
    handler_fd.store(pipe[1], .seq_cst);

    var mask = std.posix.sigemptyset();
    for (handled_signals) |sig| std.posix.sigaddset(&mask, sig);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = mask,
        .flags = std.posix.SA.RESTART,
    };
    for (handled_signals, 0..) |sig, index| {
        std.posix.sigaction(sig, null, &state.previous[index]);
        if (@intFromPtr(state.previous[index].handler.handler) != 0) continue;
        std.posix.sigaction(sig, &action, null);
        state.replaced[index] = true;
    }
}

/// Restores the replaced dispositions and stops the watcher. Only tests need
/// this; the server keeps the handlers for its whole life.
pub fn uninstallSignalHandlers() void {
    if (comptime !supported) return;
    const state = &(installed orelse return);
    for (handled_signals, 0..) |sig, index| {
        if (state.replaced[index]) std.posix.sigaction(sig, &state.previous[index], null);
    }
    handler_fd.store(-1, .seq_cst);
    // A zero byte tells the watcher to leave without stopping anything.
    writeByte(state.pipe[1], 0);
    if (state.watcher) |thread| thread.join();
    closeFd(state.pipe[0]);
    closeFd(state.pipe[1]);
    installed = null;
}

/// Clears the registry and the stopping flag between tests.
pub fn resetForTest() void {
    for (&live) |*slot| slot.store(0, .seq_cst);
    stopping.store(false, .seq_cst);
    dropped_reported.store(false, .seq_cst);
}

/// Signal handler: hands the signal number to the watcher. Only `write` is
/// called, and errno is preserved for the interrupted code.
fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    const saved_errno = if (builtin.link_libc) std.c._errno().* else {};
    defer if (builtin.link_libc) {
        std.c._errno().* = saved_errno;
    };
    const fd = handler_fd.load(.seq_cst);
    if (fd < 0) return;
    writeByte(fd, signalByte(sig));
}

fn signalByte(sig: std.posix.SIG) u8 {
    return @truncate(@as(u32, @intCast(@backingInt(sig))));
}

fn writeByte(fd: Fd, byte: u8) void {
    if (comptime !supported) return;
    const bytes = [1]u8{byte};
    while (true) switch (std.posix.errno(std.posix.system.write(fd, &bytes, 1))) {
        .INTR => continue,
        else => return,
    };
}

/// Best-effort write of `bytes` to `fd` with plain write calls (no locks).
fn writeAll(fd: Fd, bytes: []const u8) void {
    if (comptime !supported) return;
    var rest = bytes;
    while (rest.len > 0) {
        const rc = std.posix.system.write(fd, rest.ptr, rest.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => rest = rest[@intCast(rc)..],
            .INTR => continue,
            else => return,
        }
    }
}

fn closeFd(fd: Fd) void {
    if (comptime !supported) return;
    if (fd >= 0) _ = std.posix.system.close(fd);
}

/// Watcher thread: waits for the handler's byte, stops the children, runs the
/// hook, and lets the signal end the process.
fn watch() void {
    if (comptime !supported) return;
    const state = &(installed orelse return);
    const read_fd = state.pipe[0];
    const byte = readByte(read_fd) orelse return;
    if (byte == 0) return;
    const sig: std.posix.SIG = @fromBackingInt(@intCast(byte));
    terminateAll(state.options.grace_ms, read_fd);
    if (state.options.before_exit) |hook| hook();
    if (state.options.finish) |finish| return finish(sig);
    endBySignal(sig);
}

/// Blocks until one byte arrives on the wake pipe; null when it is closed.
fn readByte(fd: Fd) ?u8 {
    if (comptime !supported) return null;
    var bytes: [1]u8 = undefined;
    while (true) {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&fds, -1) catch return null;
        const n = std.posix.system.read(fd, &bytes, 1);
        switch (std.posix.errno(n)) {
            .SUCCESS => return if (n == 1) bytes[0] else null,
            .INTR, .AGAIN => continue,
            else => return null,
        }
    }
}

/// Restores the default action of `sig` and re-raises it so the process ends
/// the way the signal asked. Exits with 128 + signal if that does not end it.
fn endBySignal(sig: std.posix.SIG) noreturn {
    const default: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &default, null);
    std.posix.raise(sig) catch {};
    std.process.exit(128 +| signalByte(sig));
}

fn spawnSleeper(io: std.Io) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{ "/bin/sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

test "register, setReaper, and unregister track process groups" {
    if (comptime !supported) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();
    register(4_000_001);
    register(4_000_002);
    try std.testing.expectEqual(@as(usize, 2), liveCount());
    try std.testing.expect(anyOwnerWaited());
    setReaper(4_000_001, .unattended);
    setReaper(4_000_002, .unattended);
    try std.testing.expect(!anyOwnerWaited());
    try std.testing.expectEqual(@as(usize, 2), liveCount());
    unregister(4_000_001);
    unregister(4_000_002);
    unregister(4_000_002);
    try std.testing.expectEqual(@as(usize, 0), liveCount());
}

test "register counts groups it cannot track once every slot is taken" {
    if (comptime !supported) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();
    const first_fake: Pid = 4_100_000;
    for (0..max_live_trees) |offset| register(first_fake + @as(Pid, @intCast(offset)));
    try std.testing.expectEqual(max_live_trees, liveCount());
    const dropped_before = droppedTotal();
    register(first_fake + @as(Pid, @intCast(max_live_trees)));
    register(first_fake + @as(Pid, @intCast(max_live_trees)) + 1);
    try std.testing.expectEqual(dropped_before + 2, droppedTotal());
    try std.testing.expectEqual(max_live_trees, liveCount());
    // A freed slot is used again.
    unregister(first_fake);
    register(first_fake + @as(Pid, @intCast(max_live_trees)));
    try std.testing.expectEqual(dropped_before + 2, droppedTotal());
    try std.testing.expectEqual(max_live_trees, liveCount());
}

test "terminateAll stops a registered process group and later registrations" {
    if (comptime !supported) return error.SkipZigTest;
    const io = std.testing.io;
    resetForTest();
    defer resetForTest();

    var child = try spawnSleeper(io);
    const pid = child.id.?;
    register(pid);
    setReaper(pid, .unattended);
    terminateAll(default_grace_ms, null);
    const term = try child.wait(io);
    unregister(pid);
    try std.testing.expect(term == .signal);
    try std.testing.expect(isStopping());

    // A group registered after the stop began is killed at once.
    var late = try spawnSleeper(io);
    const late_pid = late.id.?;
    register(late_pid);
    const late_term = try late.wait(io);
    unregister(late_pid);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, late_term);
}

var test_finished_signal: std.atomic.Value(u32) = .init(0);
var test_hook_calls: std.atomic.Value(u32) = .init(0);

fn testBeforeExit() void {
    _ = test_hook_calls.fetchAdd(1, .seq_cst);
}

fn testFinish(sig: std.posix.SIG) void {
    test_finished_signal.store(signalByte(sig), .seq_cst);
}

test "a handled signal stops live process groups, runs the hook, then finishes" {
    if (comptime !supported) return error.SkipZigTest;
    const io = std.testing.io;
    resetForTest();
    defer resetForTest();

    // SIGHUP at its default gets the handler; SIGINT ignored beforehand keeps
    // being ignored.
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var saved_hup: std.posix.Sigaction = undefined;
    var saved_int: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, &default, &saved_hup);
    std.posix.sigaction(.INT, &ignore, &saved_int);
    defer std.posix.sigaction(.HUP, &saved_hup, null);
    defer std.posix.sigaction(.INT, &saved_int, null);

    test_finished_signal.store(0, .seq_cst);
    test_hook_calls.store(0, .seq_cst);
    try installSignalHandlers(.{ .before_exit = testBeforeExit, .finish = testFinish });
    var uninstalled = false;
    defer if (!uninstalled) uninstallSignalHandlers();
    try std.testing.expectError(error.AlreadyInstalled, installSignalHandlers(.{}));
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &current);
    try std.testing.expectEqual(@intFromPtr(&onSignal), @intFromPtr(current.handler.handler));
    std.posix.sigaction(.INT, null, &current);
    try std.testing.expectEqual(@intFromPtr(std.posix.SIG.IGN), @intFromPtr(current.handler.handler));

    var child = try spawnSleeper(io);
    const pid = child.id.?;
    register(pid);

    try std.posix.raise(.HUP);
    // The owner (this thread) reaps the leader, as a command runner does.
    const term = try child.wait(io);
    unregister(pid);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, term);

    var waited_ms: usize = 0;
    while (test_finished_signal.load(.seq_cst) == 0 and waited_ms < 5000) : (waited_ms += 10) {
        try io.sleep(std.Io.Duration.fromMilliseconds(10), .awake);
    }
    try std.testing.expectEqual(@as(u32, signalByte(.HUP)), test_finished_signal.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), test_hook_calls.load(.seq_cst));

    uninstallSignalHandlers();
    uninstalled = true;
    std.posix.sigaction(.HUP, null, &current);
    try std.testing.expectEqual(@intFromPtr(std.posix.SIG.DFL), @intFromPtr(current.handler.handler));
}
