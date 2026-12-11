//! Removes the generated HTTP bearer-token file when the server is stopped by
//! a signal instead of a JSON-RPC `shutdown` request. On POSIX, SIGINT
//! (Ctrl-C) and SIGTERM run a handler that deletes the file and re-raises
//! the signal with its default action, so the process still ends the way the
//! signal asked. On Windows, a console control handler does the same for
//! Ctrl-C, Ctrl-Break, closing the console, logoff, and shutdown, then lets
//! the default handler end the process. A killed or crashed server cannot
//! run either, so its file stays until the next launch on that port replaces
//! it (see token_file.publish).
//!
//! The handler only removes the file while it still holds this run's token:
//! it reads the file and compares the token's SHA-256 digest, as the clean
//! shutdown path does, so it never deletes a file another server published.
//! Everything the handler touches is prepared by `arm` in static storage;
//! the handler itself makes only async-signal-safe calls (open, read, close,
//! unlink, raise) and fixed-size computation, never allocation or locking.
//!
//! The server normally installs its stop-on-signal handlers first (see
//! infra/process/shutdown.zig), and `arm` leaves a signal that no longer has
//! its default disposition alone. That path stops the child process trees and
//! then calls `removeArmedFile` here before it re-raises the signal, so the
//! file is removed either way.
const std = @import("std");
const builtin = @import("builtin");
const http_token = @import("../../domain/http_auth.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const is_windows = builtin.os.tag == .windows;
const has_signals = !is_windows and std.posix.Sigaction != void;

/// Longest token-file path, in bytes, that `arm` accepts.
pub const max_path_bytes: usize = 4096;

/// Why `arm` did not install the handlers.
pub const ArmError = error{
    /// The path is empty, longer than `max_path_bytes`, or holds a NUL byte.
    UnsupportedTokenPath,
    /// The handlers are already installed for another file.
    AlreadyArmed,
};

/// Handler state, written by `arm` before any handler is installed and only
/// read afterwards.
const State = struct {
    /// The token file path, NUL-terminated (WTF-16 on Windows).
    path: [max_path_bytes + 1]PathChar = undefined,
    /// Code units of `path` before the NUL.
    path_len: usize = 0,
    /// SHA-256 of the token the file must hold to be removed.
    digest: [Sha256.digest_length]u8 = undefined,
};

const PathChar = if (is_windows) u16 else u8;

var state: State = .{};
/// Atomic because the stop-on-signal watcher thread reads it (`removeArmedFile`).
var armed: std.atomic.Value(bool) = .init(false);
/// A POSIX signal whose default disposition `arm` replaced, and that
/// disposition, which `disarm` restores.
const Replaced = struct {
    installed: bool = false,
    previous: if (has_signals) std.posix.Sigaction else void = undefined,
};
var replaced_int: Replaced = .{};
var replaced_term: Replaced = .{};

/// Installs the signal (POSIX) or console-control (Windows) handlers that
/// remove `path` when it still holds the token whose SHA-256 is `digest`.
/// Call once the file is published; `path` is copied. On POSIX a signal
/// keeps any disposition other than the default: a server started with
/// SIGINT ignored (a background job) still ignores Ctrl-C. A no-op on
/// targets without signals or console handlers.
pub fn arm(path: []const u8, digest: [Sha256.digest_length]u8) ArmError!void {
    if (armed.load(.seq_cst)) return error.AlreadyArmed;
    try setTarget(path, digest);
    armed.store(true, .seq_cst);
    if (is_windows) {
        _ = SetConsoleCtrlHandler(consoleHandler, 1);
    } else if (has_signals) {
        var mask = std.posix.sigemptyset();
        // One handler at a time per thread: Ctrl-C followed by SIGTERM does
        // not interrupt a removal in progress.
        std.posix.sigaddset(&mask, .INT);
        std.posix.sigaddset(&mask, .TERM);
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = signalHandler },
            .mask = mask,
            // The default action is back before the handler runs, so the
            // re-raised signal ends the process.
            .flags = std.posix.SA.RESETHAND,
        };
        installIfDefault(.INT, &action, &replaced_int);
        installIfDefault(.TERM, &action, &replaced_term);
    }
}

/// Restores the dispositions `arm` replaced. Call after the clean-shutdown
/// path has removed (or kept) the file. Idempotent.
pub fn disarm() void {
    if (!armed.load(.seq_cst)) return;
    if (is_windows) {
        _ = SetConsoleCtrlHandler(consoleHandler, 0);
    } else if (has_signals) {
        restore(.INT, &replaced_int);
        restore(.TERM, &replaced_term);
    }
    armed.store(false, .seq_cst);
}

/// True between `arm` and `disarm`.
pub fn isArmed() bool {
    return armed.load(.seq_cst);
}

/// Removes the armed token file when it still holds this run's token; a
/// no-op while nothing is armed. For a caller that handles the stop signal
/// itself (the server's stop-on-signal path) and so keeps this module's own
/// handlers from being installed.
pub fn removeArmedFile() void {
    if (!armed.load(.seq_cst)) return;
    removeIfOurs();
}

/// Records the file the handlers remove and the digest it must match.
fn setTarget(path: []const u8, digest: [Sha256.digest_length]u8) ArmError!void {
    state.path_len = try preparePath(&state.path, path);
    state.digest = digest;
}

/// Installs `action` for `sig` only while `sig` has its default disposition.
fn installIfDefault(sig: std.posix.SIG, action: *const std.posix.Sigaction, slot: *Replaced) void {
    std.posix.sigaction(sig, null, &slot.previous);
    if (@intFromPtr(slot.previous.handler.handler) != 0) return;
    std.posix.sigaction(sig, action, null);
    slot.installed = true;
}

/// Puts back the disposition `installIfDefault` replaced, if it did.
fn restore(sig: std.posix.SIG, slot: *Replaced) void {
    if (!slot.installed) return;
    std.posix.sigaction(sig, &slot.previous, null);
    slot.installed = false;
}

/// Copies `path` into `out` NUL-terminated (converted to WTF-16 on Windows)
/// and returns its length in code units. Rejects empty and over-long paths
/// and paths with a NUL byte.
pub fn preparePath(out: *[max_path_bytes + 1]PathChar, path: []const u8) ArmError!usize {
    if (path.len == 0 or path.len > max_path_bytes or std.mem.indexOfScalar(u8, path, 0) != null) return error.UnsupportedTokenPath;
    if (is_windows) {
        const len = std.unicode.wtf8ToWtf16Le(out[0..max_path_bytes], path) catch return error.UnsupportedTokenPath;
        out[len] = 0;
        return len;
    }
    @memcpy(out[0..path.len], path);
    out[path.len] = 0;
    return path.len;
}

/// The armed path as a NUL-terminated pointer.
fn armedPath() [*:0]const PathChar {
    return state.path[0..state.path_len :0].ptr;
}

/// True when `contents` (a token file's bytes) holds the token whose SHA-256
/// is `digest`. Fixed-size work, no allocation: safe in a signal handler.
pub fn holdsToken(contents: []const u8, digest: [Sha256.digest_length]u8) bool {
    const token = http_token.tokenFromFileContents(contents) catch return false;
    var actual: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(token, &actual, .{});
    return std.crypto.timing_safe.eql([Sha256.digest_length]u8, actual, digest);
}

/// Removes the armed file when it holds this run's token.
fn removeIfOurs() void {
    var contents: [http_token.max_token_file_bytes]u8 = undefined;
    const len = if (is_windows) readWindows(&contents) else readPosix(&contents);
    const read = len orelse return;
    if (!holdsToken(contents[0..read], state.digest)) return;
    if (is_windows) {
        _ = DeleteFileW(armedPath());
    } else {
        _ = std.posix.system.unlinkat(std.posix.AT.FDCWD, armedPath(), 0);
    }
}

/// Reads up to `buffer.len` bytes of the armed file with raw POSIX calls.
/// It calls `std.posix.system` directly rather than the `std.posix`
/// wrappers, whose unexpected-errno path can print a stack trace, which is
/// not async-signal-safe; any error here just keeps the file.
fn readPosix(buffer: []u8) ?usize {
    if (comptime is_windows) unreachable;
    const system = std.posix.system;
    const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true };
    const opened = system.openat(std.posix.AT.FDCWD, armedPath(), flags, @as(std.posix.mode_t, 0));
    if (std.posix.errno(opened) != .SUCCESS) return null;
    const fd: std.posix.fd_t = @intCast(opened);
    defer _ = system.close(fd);
    var total: usize = 0;
    while (total < buffer.len) {
        const n = system.read(fd, buffer[total..].ptr, buffer.len - total);
        switch (std.posix.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return null,
        }
        if (n == 0) break;
        total += @intCast(n);
    }
    return total;
}

/// Reads up to `buffer.len` bytes of the armed file with Win32 calls.
fn readWindows(buffer: []u8) ?usize {
    if (comptime !is_windows) unreachable;
    const handle = CreateFileW(armedPath(), generic_read, file_share_all, null, open_existing, 0, null);
    if (handle == invalid_handle) return null;
    defer _ = CloseHandle(handle);
    var total: usize = 0;
    while (total < buffer.len) {
        var n: u32 = 0;
        if (ReadFile(handle, buffer[total..].ptr, @intCast(buffer.len - total), &n, null) == 0) return null;
        if (n == 0) break;
        total += n;
    }
    return total;
}

/// SIGINT/SIGTERM handler: remove the file, then re-raise the signal, which
/// SA_RESETHAND has already reset to its default action.
fn signalHandler(sig: std.posix.SIG) callconv(.c) void {
    removeIfOurs();
    std.posix.raise(sig) catch {};
}

/// Console control events that end the process.
const ctrl_c_event = 0;
const ctrl_break_event = 1;
const ctrl_close_event = 2;
const ctrl_logoff_event = 5;
const ctrl_shutdown_event = 6;

/// Console control handler: remove the file, then return FALSE so the next
/// handler (ultimately the default one, which exits) runs.
fn consoleHandler(ctrl_type: u32) callconv(if (is_windows) .winapi else .c) i32 {
    switch (ctrl_type) {
        ctrl_c_event, ctrl_break_event, ctrl_close_event, ctrl_logoff_event, ctrl_shutdown_event => removeIfOurs(),
        else => {},
    }
    return 0;
}

const Handle = ?*anyopaque;
const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));
const generic_read: u32 = 0x80000000;
const file_share_all: u32 = 0x1 | 0x2 | 0x4;
const open_existing: u32 = 3;

const HandlerRoutine = *const fn (u32) callconv(if (is_windows) .winapi else .c) i32;
extern "kernel32" fn SetConsoleCtrlHandler(routine: ?HandlerRoutine, add: i32) callconv(.winapi) i32;
extern "kernel32" fn DeleteFileW(path: [*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn CreateFileW(path: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: Handle) callconv(.winapi) Handle;
extern "kernel32" fn ReadFile(handle: Handle, buffer: [*]u8, to_read: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(handle: Handle) callconv(.winapi) i32;

test "preparePath NUL-terminates the path and rejects unusable ones" {
    var buffer: [max_path_bytes + 1]PathChar = undefined;
    const len = try preparePath(&buffer, "/work/.zigars-cache/http-8080.token");
    try std.testing.expectEqual(@as(usize, 35), len);
    try std.testing.expectEqual(@as(PathChar, 0), buffer[len]);
    try std.testing.expectEqual(@as(PathChar, 'h'), buffer[20]);
    try std.testing.expectError(error.UnsupportedTokenPath, preparePath(&buffer, ""));
    try std.testing.expectError(error.UnsupportedTokenPath, preparePath(&buffer, "a\x00b"));
    const long: [max_path_bytes + 1]u8 = @splat('a');
    try std.testing.expectError(error.UnsupportedTokenPath, preparePath(&buffer, &long));
    try std.testing.expectEqual(@as(usize, max_path_bytes), try preparePath(&buffer, long[0..max_path_bytes]));
}

test "holdsToken matches only the digest of the file's token" {
    const token: [64]u8 = @splat('a');
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&token, &digest, .{});
    try std.testing.expect(holdsToken(&(token ++ "\n".*), digest));
    try std.testing.expect(!holdsToken(&(@as([64]u8, @splat('b')) ++ "\n".*), digest));
    try std.testing.expect(!holdsToken("", digest));
}

test "the signal-time removal deletes only a file that holds this run's token" {
    if (comptime is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "http-8080.token" });
    defer allocator.free(path);

    const token: [64]u8 = @splat('c');
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&token, &digest, .{});
    try setTarget(path, digest);

    // Another server's token: kept.
    try tmp.dir.writeFile(io, .{ .sub_path = "http-8080.token", .data = &(@as([64]u8, @splat('d')) ++ "\n".*) });
    removeIfOurs();
    _ = try std.Io.Dir.cwd().statFile(io, path, .{});

    // This run's token: removed; a second run finds nothing to do.
    try tmp.dir.writeFile(io, .{ .sub_path = "http-8080.token", .data = &(token ++ "\n".*) });
    removeIfOurs();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
    removeIfOurs();
}

test "removeArmedFile removes the token file only while armed" {
    if (comptime !has_signals) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "http-8081.token" });
    defer allocator.free(path);

    const token: [64]u8 = @splat('e');
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&token, &digest, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "http-8081.token", .data = &(token ++ "\n".*) });

    // Not armed: the file stays.
    removeArmedFile();
    _ = try std.Io.Dir.cwd().statFile(io, path, .{});

    // Armed while the stop signals are already handled elsewhere (not at
    // their default disposition): `arm` installs nothing, and the external
    // handler's call still removes the file.
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var saved_int: std.posix.Sigaction = undefined;
    var saved_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &ignore, &saved_int);
    std.posix.sigaction(.TERM, &ignore, &saved_term);
    defer std.posix.sigaction(.INT, &saved_int, null);
    defer std.posix.sigaction(.TERM, &saved_term, null);
    try arm(path, digest);
    defer disarm();
    try std.testing.expect(!replaced_int.installed and !replaced_term.installed);
    removeArmedFile();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
}

test "arm and disarm install handlers once and only for default dispositions" {
    if (comptime !has_signals) return error.SkipZigTest;
    const digest: [Sha256.digest_length]u8 = @splat(0);
    // SIGINT at its default gets the handler; SIGTERM ignored before arming
    // stays ignored.
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var saved_int: std.posix.Sigaction = undefined;
    var saved_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &default, &saved_int);
    std.posix.sigaction(.TERM, &ignore, &saved_term);
    defer std.posix.sigaction(.INT, &saved_int, null);
    defer std.posix.sigaction(.TERM, &saved_term, null);

    try arm("/nonexistent/zigars-token-cleanup-test.token", digest);
    defer disarm();
    try std.testing.expect(isArmed());
    try std.testing.expectError(error.AlreadyArmed, arm("/other.token", digest));
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &current);
    try std.testing.expectEqual(@intFromPtr(&signalHandler), @intFromPtr(current.handler.handler));
    std.posix.sigaction(.TERM, null, &current);
    try std.testing.expectEqual(@intFromPtr(std.posix.SIG.IGN), @intFromPtr(current.handler.handler));

    disarm();
    try std.testing.expect(!isArmed());
    std.posix.sigaction(.INT, null, &current);
    try std.testing.expectEqual(@intFromPtr(std.posix.SIG.DFL), @intFromPtr(current.handler.handler));
}
