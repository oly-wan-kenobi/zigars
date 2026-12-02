//! Listening socket for the built-in HTTP transport.
//!
//! On POSIX the socket sets `SO_REUSEADDR` so a restarted server can bind its
//! port at once instead of failing with `AddressInUse` while connections from
//! the previous run sit in TIME_WAIT. It deliberately does not set
//! `SO_REUSEPORT` (which `std.Io.net.IpAddress.listen` pairs with the reuse
//! option): that would let a second server, started by mistake on the same
//! port, bind successfully and silently split the traffic. Windows binds a port
//! held only by TIME_WAIT connections without any option, and its
//! `SO_REUSEADDR` permits port takeover, so there the default listener is kept.
const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;
const net = std.Io.net;
const Threaded = std.Io.Threaded;

/// Errors from opening the listener.
pub const ListenError = net.IpAddress.ListenError || error{ReuseAddressUnsupported};

/// Opens a TCP listener on `address`. See the module documentation for the
/// socket options it sets.
pub fn listen(io: std.Io, address: *const net.IpAddress) ListenError!net.Server {
    return if (comptime posix_sockets) listenPosix(address) else address.listen(io, .{});
}

/// Wakes a thread blocked in `accept` on `server` so it can observe a stop
/// request: shutting the listening socket down makes Linux fail the pending
/// accept, and a throwaway loopback connection covers platforms where shutdown
/// does not interrupt it. Both steps are best effort. Windows rejects a
/// shutdown of a listening socket (`STATUS_INVALID_PARAMETER`, which a debug
/// build reports with a stack trace), so there only the connection is used.
pub fn wakeAccept(io: std.Io, server: *const net.Server) void {
    if (builtin.os.tag != .windows) {
        const as_stream: net.Stream = .{ .socket = server.socket };
        as_stream.shutdown(io, .both) catch {};
    }
    const wake = server.socket.address.connect(io, .{ .mode = .stream }) catch return;
    wake.close(io);
}

const posix_sockets = builtin.os.tag != .windows and builtin.os.tag != .wasi;

fn listenPosix(address: *const net.IpAddress) ListenError!net.Server {
    const family = Threaded.posixAddressFamily(address);
    const cloexec_flag: u32 = if (Threaded.socket_flags_unsupported) 0 else posix.SOCK.CLOEXEC;
    const socket_rc = posix.system.socket(family, posix.SOCK.STREAM | cloexec_flag, posix.IPPROTO.TCP);
    const fd: posix.socket_t = switch (posix.errno(socket_rc)) {
        .SUCCESS => @intCast(socket_rc),
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    };
    errdefer _ = posix.system.close(fd);
    if (Threaded.socket_flags_unsupported) {
        switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC)))) {
            .SUCCESS => {},
            else => return error.Unexpected,
        }
    }

    const enable: c_int = 1;
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&enable)) catch return error.ReuseAddressUnsupported;

    var storage: Threaded.PosixAddress = undefined;
    var addr_len = Threaded.addressToPosix(address, &storage);
    switch (posix.errno(posix.system.bind(fd, &storage.any, addr_len))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .NOMEM, .NOBUFS => return error.SystemResources,
        else => return error.Unexpected,
    }
    switch (posix.errno(posix.system.listen(fd, net.default_kernel_backlog))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        else => return error.Unexpected,
    }
    // Read back the bound address so an ephemeral port request learns its port.
    switch (posix.errno(posix.system.getsockname(fd, &storage.any, &addr_len))) {
        .SUCCESS => {},
        else => return error.Unexpected,
    }
    return .{
        .socket = .{ .handle = fd, .address = Threaded.addressFromPosix(&storage) },
        .options = {},
    };
}
