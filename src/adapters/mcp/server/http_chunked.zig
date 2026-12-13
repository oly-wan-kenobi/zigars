//! Bounded decoder for an HTTP/1.1 `Transfer-Encoding: chunked` request body
//! (RFC 9112 section 7.1).
//!
//! The transport does not use std's chunked reader for request bodies: that
//! reader adds to a peer-chosen chunk length without an overflow check, so a
//! size line of `ffffffffffffffff` aborts the process. This decoder parses the
//! size line itself with checked arithmetic and compares every chunk against
//! the bytes still allowed before it reads or allocates anything for it. It is
//! strict about framing: a size is one or more hex digits, optionally followed
//! by `;extension`, then CRLF; chunk data is followed by CRLF; the last chunk
//! is followed by optional trailer fields (read and ignored) and an empty line.
//!
//! Nothing here knows about sockets or deadlines: it pulls from the
//! connection's `std.Io.Reader`, so the caller's read phase and its deadline
//! cover every byte.
const std = @import("std");

/// Longest chunk-size line accepted, in bytes before its CRLF: the hex digits
/// and any chunk extensions.
pub const max_size_line_len: usize = 256;

/// Most bytes of trailer fields accepted after the last chunk.
pub const max_trailer_len: usize = 4096;

/// Chunk data is copied in steps of at most this many bytes, so memory grows
/// with what the peer has actually sent, not with what a size line claims.
const read_step: usize = 64 * 1024;

pub const Error = error{
    /// The framing is not valid chunked encoding.
    Malformed,
    /// The decoded body would exceed the caller's limit.
    TooLarge,
    /// The stream ended or failed before the body was complete.
    ReadFailed,
    OutOfMemory,
};

/// Decodes one whole chunked body from `in`, through the empty line that ends
/// it, and returns the data (caller owns it). Fails with `TooLarge` as soon as
/// a size line announces more than `max_len` bytes in total; nothing of that
/// chunk is read.
pub fn readAll(allocator: std.mem.Allocator, in: *std.Io.Reader, max_len: usize) Error![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);
    while (true) {
        const size = try readChunkSize(in);
        if (size == 0) break;
        if (size > max_len - body.items.len) return error.TooLarge;
        var remaining: usize = @intCast(size);
        while (remaining > 0) {
            const step = @min(remaining, read_step);
            try body.ensureUnusedCapacity(allocator, step);
            try readExact(in, body.unusedCapacitySlice()[0..step]);
            body.items.len += step;
            remaining -= step;
        }
        if (try takeByte(in) != '\r' or try takeByte(in) != '\n') return error.Malformed;
    }
    try skipTrailers(in);
    return body.toOwnedSlice(allocator);
}

/// Reads one `chunk-size [chunk-ext] CRLF` line and returns the size.
fn readChunkSize(in: *std.Io.Reader) Error!u64 {
    var size: u64 = 0;
    var line_len: usize = 0;
    var c = try takeByte(in);
    while (std.fmt.charToDigit(c, 16)) |digit| : (c = try takeByte(in)) {
        line_len += 1;
        if (line_len > max_size_line_len) return error.Malformed;
        // A size that does not fit in 64 bits is larger than any limit.
        size = std.math.mul(u64, size, 16) catch return error.TooLarge;
        size = std.math.add(u64, size, digit) catch return error.TooLarge;
    } else |_| {}
    if (line_len == 0) return error.Malformed;
    if (c == ';') {
        // Chunk extensions carry nothing this server uses; skip to the CR.
        while (true) {
            c = try takeByte(in);
            if (c == '\r') break;
            line_len += 1;
            if (line_len > max_size_line_len) return error.Malformed;
            if (c != '\t' and (c < 0x20 or c == 0x7f)) return error.Malformed;
        }
    }
    if (c != '\r' or try takeByte(in) != '\n') return error.Malformed;
    return size;
}

/// Consumes the trailer section after the last chunk: zero or more field
/// lines, then the empty line that ends the message.
fn skipTrailers(in: *std.Io.Reader) Error!void {
    var total: usize = 0;
    while (true) {
        var line_len: usize = 0;
        while (true) {
            const c = try takeByte(in);
            if (c == '\r') break;
            if (c != '\t' and (c < 0x20 or c == 0x7f)) return error.Malformed;
            line_len += 1;
            total += 1;
            if (total > max_trailer_len) return error.Malformed;
        }
        if (try takeByte(in) != '\n') return error.Malformed;
        if (line_len == 0) return;
    }
}

fn takeByte(in: *std.Io.Reader) Error!u8 {
    return in.takeByte() catch error.ReadFailed;
}

fn readExact(in: *std.Io.Reader, dest: []u8) Error!void {
    in.readSliceAll(dest) catch return error.ReadFailed;
}
