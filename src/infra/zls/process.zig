//! ZLS child process lifecycle: spawn, bounded stop, pipe hand-off, and restart.
//! The process owns its stdin/stdout/stderr pipes until `detachPipes` transfers
//! them to an LspClient. After detach, `deinit`/`kill` no longer close those handles.
//!
//! ZLS runs as the leader of its own process tree (a process group on POSIX, a
//! Job Object on Windows), so stopping it also stops the `zig` processes it
//! started, and a hung ZLS can be ended without waiting for it to cooperate.
const builtin = @import("builtin");
const std = @import("std");
const process_tree = @import("../process/process_tree.zig");
const shutdown = @import("../process/shutdown.zig");

/// Manages ZLS child process lifecycle: spawn, health check, restart.
pub const ZlsProcess = struct {
    /// Poll interval while `stop` waits for ZLS to exit on its own.
    const exit_poll_ms: i64 = 10;

    tree: ?process_tree.ProcessTree = null,
    allocator: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    zls_path: []const u8,
    restart_count: u32 = 0,
    max_restarts: u32 = 5,
    /// Borrowed child environment (the allowlisted map built at startup);
    /// null inherits the server environment.
    environ_map: ?*const std.process.Environ.Map = null,

    /// Stores process configuration; `spawn` creates the child owned by `deinit`.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, workspace_path: []const u8, zls_path: []const u8) ZlsProcess {
        return .{
            .allocator = allocator,
            .io = io,
            .workspace_path = workspace_path,
            .zls_path = zls_path,
        };
    }

    /// Spawns ZLS with piped stdin/stdout/stderr. Kills any existing child first.
    /// After a successful spawn the pipes are owned by this ZlsProcess until `detachPipes`.
    pub fn spawn(self: *ZlsProcess) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (self.tree != null) {
            self.kill();
        }

        const tree = try process_tree.ProcessTree.spawn(self.io, .{
            .argv = &.{self.zls_path},
            .cwd = .{ .path = self.workspace_path },
            .environ_map = self.environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        // No thread waits on ZLS, so a server stop must not wait for it either.
        if (comptime shutdown.supported) {
            if (tree.child.id) |pid| shutdown.setReaper(pid, .unattended);
        }
        self.tree = tree;
    }

    /// Returns the ZLS stdin pipe, or null if not yet spawned or already detached.
    pub fn getStdin(self: *ZlsProcess) ?std.Io.File {
        const tree = self.tree orelse return null;
        return tree.child.stdin;
    }

    /// Returns the ZLS stdout pipe, or null if not yet spawned or already detached.
    pub fn getStdout(self: *ZlsProcess) ?std.Io.File {
        const tree = self.tree orelse return null;
        return tree.child.stdout;
    }

    /// Returns the ZLS stderr pipe, or null if not yet spawned or already detached.
    pub fn getStderr(self: *ZlsProcess) ?std.Io.File {
        const tree = self.tree orelse return null;
        return tree.child.stderr;
    }

    /// Reports whether a child process slot is present (does not probe the OS).
    pub fn isAlive(self: *ZlsProcess) bool {
        return self.tree != null;
    }

    /// Stops the ZLS process tree and clears the child slot: gives ZLS up to
    /// `exit_grace_ms` to exit on its own (after an LSP `exit`), then
    /// terminates the whole tree (SIGTERM, a bounded grace, SIGKILL on POSIX)
    /// and reaps ZLS. Returns in bounded time even when ZLS hangs. No-op when
    /// not alive.
    ///
    /// A ZLS that exits by itself within the grace does not take the rest of
    /// its tree with it: `zig` children it started (build-on-save, `zig env`)
    /// stay in its process group. So the group is ended in that case too. On
    /// Linux the exit is seen without reaping ZLS (`exitedUnreaped`), so
    /// `terminate` still signals the group while ZLS's pid names it; on other
    /// POSIX systems ZLS is reaped first and its group is sent SIGKILL by the
    /// pid it had (as `terminate` does after a reap); on Windows the reap
    /// closes the Job Object, which ends the descendants.
    pub fn stop(self: *ZlsProcess, exit_grace_ms: i64) void {
        if (self.tree) |*tree| {
            defer self.tree = null;
            const group = groupId(tree);
            var waited_ms: i64 = 0;
            while (waited_ms < exit_grace_ms) : (waited_ms += exit_poll_ms) {
                if (comptime builtin.os.tag == .linux) {
                    if (tree.exitedUnreaped()) break;
                } else {
                    const exited = tree.pollExit(self.io) catch break;
                    if (exited != null) return killGroupAfterReap(group);
                }
                self.io.sleep(std.Io.Duration.fromMilliseconds(exit_poll_ms), .awake) catch break;
            }
            tree.terminate(self.io);
        }
    }

    /// Kills the ZLS process tree and clears the child slot. No-op when not alive.
    pub fn kill(self: *ZlsProcess) void {
        self.stop(0);
    }

    /// Transfers pipe handle ownership to an external owner (typically LspClient).
    /// Nulls out stdin/stdout/stderr so kill/deinit no longer close them.
    pub fn detachPipes(self: *ZlsProcess) void {
        if (self.tree) |*tree| {
            tree.child.stdin = null;
            tree.child.stdout = null;
            tree.child.stderr = null;
        }
    }

    /// Kills the current child and spawns a replacement, incrementing restart_count.
    /// Returns false (without error) when max_restarts is already reached, or when the
    /// spawn attempt fails — in the latter case restart_count is still incremented.
    pub fn restart(self: *ZlsProcess) !bool {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (self.restart_count >= self.max_restarts) {
            return false;
        }
        self.kill();
        self.restart_count += 1;
        self.spawn() catch return false;
        return true;
    }

    /// Releases owned allocations/resources; callers must not use the value afterward.
    pub fn deinit(self: *ZlsProcess) void {
        self.kill();
    }
};

/// The process-group id led by ZLS (its pid) on POSIX, null elsewhere or once
/// it has been reaped.
fn groupId(tree: *const process_tree.ProcessTree) ?std.posix.pid_t {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return null;
    return tree.child.id;
}

/// Sends SIGKILL to the process group ZLS led, after ZLS itself has been
/// reaped. An empty group (ESRCH) is fine. No-op without a group id.
fn killGroupAfterReap(group: ?std.posix.pid_t) void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const pid = group orelse return;
    while (true) switch (std.posix.errno(std.posix.system.kill(-pid, .KILL))) {
        .INTR => continue,
        else => return,
    };
}
