//! Token files for the HTTP transport's bearer token: reading the file named
//! by `--http-token-file`, and publishing the generated per-launch token as an
//! owner-only file in the zigars cache directory (src/domain/http_auth.zig
//! holds the token rules and the file name).
const std = @import("std");

const Io = std.Io;

/// Owner read and write only (0600) on POSIX. Windows has no mode bits: there
/// the file inherits the access control list of the cache directory.
pub const private_permissions: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode"))
    .fromMode(0o600)
else
    .default_file;

/// Reads the file at `path` (absolute, or relative to the current directory)
/// into `allocator`-owned memory, failing with `error.StreamTooLong` past
/// `max_bytes`. The caller frees it, after wiping it with `std.crypto.secureZero`.
pub fn read(io: Io, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_bytes + 1));
}

/// True when a POSIX file's mode lets its group or other users read or write
/// it. False on Windows, and when the file cannot be inspected.
pub fn accessibleToOthers(io: Io, path: []const u8) bool {
    if (comptime !@hasDecl(Io.File.Permissions, "toMode")) return false;
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.permissions.toMode() & 0o066 != 0;
}

/// Writes `token` and a newline to `dir_path/name` with
/// `private_permissions`, creating `dir_path` when it is missing. An existing
/// entry of that name (a stale file from a server that was killed, or a
/// symlink planted there) is removed first and the file is created
/// exclusively, so a planted symlink is replaced and never followed.
pub fn publish(io: Io, dir_path: []const u8, name: []const u8, token: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    const file = try dir.createFile(io, name, .{ .exclusive = true, .permissions = private_permissions });
    defer file.close(io);
    errdefer dir.deleteFile(io, name) catch {};
    try file.writePositionalAll(io, token, 0);
    try file.writePositionalAll(io, "\n", token.len);
}

/// Deletes the file at `path`; a file that is already gone is not an error.
pub fn remove(io: Io, path: []const u8) !void {
    Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}
