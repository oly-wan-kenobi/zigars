//! Frame encoder and decoder for the Zig 0.17 build server protocol
//! (`zig build --listen=-`), plus a decoder for the `std.zig.ErrorBundle`
//! payloads it carries. See docs/build-server-protocol.md for the wire format
//! and session flow captured from Zig 0.17.1.
//!
//! Every message in both directions is an 8-byte little-endian header
//! (`tag: u32`, `bytes_len: u32`, the body length) followed by the body. The
//! bytes come from a subprocess, so every decoder bounds-checks its input and
//! returns `error.Malformed` instead of trusting a length or an index; zigars
//! does not decode the payloads with its own `std.zig` types, which belong to
//! the Zig release zigars was built with, not the project's. Pure: no IO.
//! Decoded slices borrow from the body unless a function says it allocates.
const std = @import("std");
const compiler_output = @import("compiler_output.zig");

const Allocator = std.mem.Allocator;

/// Protocol version this decoder understands (`std.zig.Server.build_system_version`
/// in Zig 0.17.1). A session that announces another version is not used.
pub const build_system_version: u32 = 1;

/// Size of a message header.
pub const header_len = 8;

/// Flag zigars adds to `zig build` to start a protocol session on stdio.
/// Callers can never pass it themselves (src/domain/zig/build_flags.zig).
pub const listen_flag = "--listen=-";

/// Server-to-client message tags (`std.zig.Server.Message.Tag`, build
/// protocol range). Any other value is unknown to this decoder.
pub const ServerTag = enum(u32) {
    bsp_handshake = 0x8000_0000,
    bsp_configuration = 0x8000_0001,
    bsp_configuration_failed = 0x8000_0002,
    bsp_build_started = 0x8000_0003,
    bsp_build_completed = 0x8000_0004,
    bsp_step_started = 0x8000_0005,
    bsp_step_completed = 0x8000_0006,
    _,

    /// Stable name for a tag; `unknown` for values outside the protocol.
    pub fn name(self: ServerTag) []const u8 {
        return switch (self) {
            .bsp_handshake => "bsp_handshake",
            .bsp_configuration => "bsp_configuration",
            .bsp_configuration_failed => "bsp_configuration_failed",
            .bsp_build_started => "bsp_build_started",
            .bsp_build_completed => "bsp_build_completed",
            .bsp_step_started => "bsp_step_started",
            .bsp_step_completed => "bsp_step_completed",
            _ => "unknown",
        };
    }
};

/// Client-to-server message tags (`std.zig.Client.Message.Tag`).
pub const ClientTag = enum(u32) {
    exit = 0,
    bsp_build_steps = 0x8000_0000,
    _,
};

/// Errors for bytes that do not match the protocol.
pub const DecodeError = error{Malformed};

/// A decoded message header.
pub const Header = struct {
    tag: ServerTag,
    /// Body length in bytes (the header itself excluded).
    len: u32,
};

/// Decodes a message header.
pub fn decodeHeader(bytes: *const [header_len]u8) Header {
    return .{
        .tag = @fromBackingInt(@intCast(std.mem.readInt(u32, bytes[0..4], .little))),
        .len = std.mem.readInt(u32, bytes[4..8], .little),
    };
}

/// Encodes a header for a client message.
pub fn encodeHeader(tag: ClientTag, len: u32) [header_len]u8 {
    var bytes: [header_len]u8 = undefined;
    std.mem.writeInt(u32, bytes[0..4], @backingInt(tag), .little);
    std.mem.writeInt(u32, bytes[4..8], len, .little);
    return bytes;
}

/// The `exit` message: the server exits cleanly once it reads it.
pub fn encodeExit() [header_len]u8 {
    return encodeHeader(.exit, 0);
}

/// Encodes a `bsp_build_steps` message (header included) asking the server
/// to make `steps`, which are configuration step indices. Caller owns the bytes.
pub fn encodeBuildSteps(allocator: Allocator, steps: []const u32, watch: bool) Allocator.Error![]u8 {
    const body_len = 8 + 4 * steps.len;
    const bytes = try allocator.alloc(u8, header_len + body_len);
    const header = encodeHeader(.bsp_build_steps, @intCast(body_len));
    @memcpy(bytes[0..header_len], &header);
    std.mem.writeInt(u32, bytes[8..12], @intCast(steps.len), .little);
    std.mem.writeInt(u32, bytes[12..16], @intFromBool(watch), .little);
    for (steps, 0..) |step, i| std.mem.writeInt(u32, bytes[16 + 4 * i ..][0..4], step, .little);
    return bytes;
}

/// `bsp_handshake` body.
pub const Handshake = struct {
    version: u32,
    file_system_watch_supported: bool,
};

/// Decodes a `bsp_handshake` body. Trailing bytes are ignored: later protocol
/// versions may append fields.
pub fn decodeHandshake(body: []const u8) DecodeError!Handshake {
    if (body.len < 8) return error.Malformed;
    const flags = std.mem.readInt(u32, body[4..8], .little);
    return .{ .version = std.mem.readInt(u32, body[0..4], .little), .file_system_watch_supported = flags & 1 != 0 };
}

/// Decodes a `bsp_step_started` body (a step index).
pub fn decodeStepIndex(body: []const u8) DecodeError!u32 {
    if (body.len < 4) return error.Malformed;
    return std.mem.readInt(u32, body[0..4], .little);
}

/// Final status of a completed step.
pub const StepStatus = enum {
    success,
    failure,
    skipped,
    skipped_oom,
    /// A status value this decoder does not know.
    unknown,

    fn fromInt(value: u32) StepStatus {
        return switch (value) {
            0 => .success,
            1 => .failure,
            2 => .skipped,
            3 => .skipped_oom,
            else => .unknown,
        };
    }

    /// Stable serialized name.
    pub fn text(self: StepStatus) []const u8 {
        return @tagName(self);
    }
};

/// Directory a generated file path is relative to (`std.zig.Server.Message.PathPrefix`).
pub const PathPrefix = enum {
    cwd,
    zig_lib,
    local_cache,
    global_cache,
    build_root,
    unknown,

    fn fromByte(value: u8) PathPrefix {
        return switch (value) {
            0 => .cwd,
            1 => .zig_lib,
            2 => .local_cache,
            3 => .global_cache,
            4 => .build_root,
            else => .unknown,
        };
    }

    /// Stable serialized name.
    pub fn text(self: PathPrefix) []const u8 {
        return @tagName(self);
    }
};

/// A file a step generated (an installed binary, emitted docs, ...).
pub const GeneratedFile = struct {
    index: u32,
    prefix: PathPrefix,
    /// Borrowed from the message body.
    sub_path: []const u8,
};

/// Raw error bundle: `extra` is decoded from little-endian (allocated),
/// `string_bytes` borrows from the message body.
pub const ErrorBundle = struct {
    extra: []const u32 = &.{},
    string_bytes: []const u8 = "",

    /// True when the bundle holds no error messages.
    pub fn isEmpty(self: ErrorBundle) bool {
        return self.extra.len == 0;
    }

    /// Frees `extra`.
    pub fn deinit(self: ErrorBundle, allocator: Allocator) void {
        allocator.free(self.extra);
    }
};

/// A decoded bundle and the number of bytes it took.
pub const DecodedBundle = struct { bundle: ErrorBundle, consumed: usize };

/// Decodes an error bundle (`extra_len`, `string_bytes_len`, `extra`,
/// `string_bytes`) at the start of `bytes`; returns it with the number of bytes
/// read. The caller frees the bundle with `deinit`.
pub fn decodeErrorBundle(allocator: Allocator, bytes: []const u8) (Allocator.Error || DecodeError)!DecodedBundle {
    if (bytes.len < 8) return error.Malformed;
    const extra_len = std.mem.readInt(u32, bytes[0..4], .little);
    const string_len = std.mem.readInt(u32, bytes[4..8], .little);
    return bundleParts(allocator, extra_len, string_len, bytes, 8);
}

/// Decodes the `extra` words and `string_bytes` that start at `start` in
/// `bytes`; returns the bundle and the offset just past it.
fn bundleParts(allocator: Allocator, extra_len: u32, string_len: u32, bytes: []const u8, start: usize) (Allocator.Error || DecodeError)!DecodedBundle {
    const extra_bytes = std.math.mul(usize, extra_len, 4) catch return error.Malformed;
    const end = std.math.add(usize, start + extra_bytes, string_len) catch return error.Malformed;
    if (bytes.len < end) return error.Malformed;
    const extra = try allocator.alloc(u32, extra_len);
    for (extra, 0..) |*word, i| word.* = std.mem.readInt(u32, bytes[start + 4 * i ..][0..4], .little);
    return .{ .bundle = .{ .extra = extra, .string_bytes = bytes[start + extra_bytes .. end] }, .consumed = end };
}

/// Decodes a `bsp_configuration_failed` body (an error bundle).
pub fn decodeConfigurationFailed(allocator: Allocator, body: []const u8) (Allocator.Error || DecodeError)!ErrorBundle {
    return (try decodeErrorBundle(allocator, body)).bundle;
}

/// A decoded `bsp_step_completed` body.
pub const StepCompleted = struct {
    step_index: u32,
    status: StepStatus,
    errors: ErrorBundle,
    /// Allocated; each `sub_path` borrows from the body.
    generated_files: []const GeneratedFile,

    /// Frees the bundle words and the generated-file list.
    pub fn deinit(self: StepCompleted, allocator: Allocator) void {
        self.errors.deinit(allocator);
        allocator.free(self.generated_files);
    }
};

/// Most generated files read from one completed step.
pub const max_generated_files: usize = 4096;

/// Decodes a `bsp_step_completed` body: `step_index`, `status`, the error
/// bundle header, `generated_files_len`, the bundle, the `GeneratedFile`
/// records, then each file's prefix byte and sub path.
pub fn decodeStepCompleted(allocator: Allocator, body: []const u8) (Allocator.Error || DecodeError)!StepCompleted {
    if (body.len < 20) return error.Malformed;
    const step_index = std.mem.readInt(u32, body[0..4], .little);
    const status = StepStatus.fromInt(std.mem.readInt(u32, body[4..8], .little));
    const files_len = std.mem.readInt(u32, body[16..20], .little);
    if (files_len > max_generated_files) return error.Malformed;
    // The bundle header sits in the fixed part; its words and strings follow it.
    const extra_len = std.mem.readInt(u32, body[8..12], .little);
    const string_len = std.mem.readInt(u32, body[12..16], .little);
    const decoded = try bundleParts(allocator, extra_len, string_len, body, 20);
    const bundle = decoded.bundle;
    errdefer bundle.deinit(allocator);

    var offset: usize = decoded.consumed;
    const records_len = 8 * @as(usize, files_len);
    if (body.len - offset < records_len) return error.Malformed;
    const files = try allocator.alloc(GeneratedFile, files_len);
    errdefer allocator.free(files);
    var paths_offset = offset + records_len;
    for (files, 0..) |*file, i| {
        const record = body[offset + 8 * i ..][0..8];
        const path_len = std.mem.readInt(u32, record[4..8], .little);
        if (body.len - paths_offset < 1 + @as(usize, path_len)) return error.Malformed;
        file.* = .{
            .index = std.mem.readInt(u32, record[0..4], .little),
            .prefix = PathPrefix.fromByte(body[paths_offset]),
            .sub_path = body[paths_offset + 1 ..][0..path_len],
        };
        paths_offset += 1 + path_len;
    }
    offset = paths_offset;
    if (offset != body.len) return error.Malformed;
    return .{ .step_index = step_index, .status = status, .errors = bundle, .generated_files = files };
}

/// One reference-trace entry under a diagnostic.
pub const Reference = struct {
    /// Declaration that referenced the erroring code; for the closing entry
    /// with no location, `hidden` says how many references were omitted.
    decl_name: []const u8,
    path: ?[]const u8 = null,
    line: ?i64 = null,
    column: ?i64 = null,
    hidden: ?u32 = null,
};

/// One diagnostic from an error bundle, in the line shape of
/// compiler_output.CompilerLine plus what the bundle adds.
pub const Diagnostic = struct {
    /// `severity` is `error` or `note`; `raw` is the allocated
    /// `path:line:column: severity: message` line the compiler prints.
    line: compiler_output.CompilerLine,
    /// The source line the location points into, when the bundle has it.
    source_line: ?[]const u8 = null,
    /// How many times the compiler reported this message (redundant copies).
    count: u32 = 1,
    notes: []const Diagnostic = &.{},
    reference_trace: []const Reference = &.{},
};

/// Decoded diagnostics of one bundle. Strings borrow from the bundle's
/// `string_bytes`; `raw` lines and the slices are allocated (use an arena).
pub const Diagnostics = struct {
    items: []const Diagnostic,
    /// `@compileLog` output, when the bundle carries any.
    compile_log: ?[]const u8 = null,

    /// Number of top-level error messages.
    pub fn errorCount(self: Diagnostics) usize {
        return self.items.len;
    }
};

/// Most top-level messages decoded from one bundle.
pub const max_messages: usize = 10_000;
/// Most nested note levels followed.
pub const max_note_depth: usize = 4;
/// Most reference-trace entries kept per location.
pub const max_references: usize = 64;
/// Most messages (errors and notes together) decoded from one bundle. Notes
/// refer to messages by index, so a bundle whose notes point back at the
/// same message would otherwise decode that message over and over, up to
/// `max_note_depth` levels deep.
pub const max_decoded_messages: usize = 50_000;

/// Decodes the messages of `bundle` into diagnostics. Allocates with
/// `allocator` (meant for an arena; partial results are not freed on error).
pub fn diagnostics(allocator: Allocator, bundle: ErrorBundle) (Allocator.Error || DecodeError)!Diagnostics {
    if (bundle.isEmpty()) return .{ .items = &.{} };
    var reader: BundleReader = .{ .bundle = bundle };
    const list_len = try reader.word(0);
    const list_start = try reader.word(1);
    const log_index = try reader.word(2);
    if (list_len > max_messages) return error.Malformed;
    const items = try allocator.alloc(Diagnostic, list_len);
    for (items, 0..) |*item, i| {
        const message_index = try reader.word(std.math.add(usize, list_start, i) catch return error.Malformed);
        item.* = try reader.message(allocator, message_index, "error", 0);
    }
    const compile_log = if (log_index == 0) null else try reader.string(log_index);
    return .{ .items = items, .compile_log = if (compile_log) |text| (if (text.len == 0) null else text) else null };
}

/// Bounds-checked access to a bundle's words and strings.
const BundleReader = struct {
    bundle: ErrorBundle,
    /// Messages left to decode before the bundle is rejected.
    remaining: usize = max_decoded_messages,

    fn word(self: BundleReader, index: usize) DecodeError!u32 {
        if (index >= self.bundle.extra.len) return error.Malformed;
        return self.bundle.extra[index];
    }

    fn string(self: BundleReader, index: u32) DecodeError![]const u8 {
        const bytes = self.bundle.string_bytes;
        if (index >= bytes.len) return error.Malformed;
        const end = std.mem.indexOfScalarPos(u8, bytes, index, 0) orelse return error.Malformed;
        return bytes[index..end];
    }

    fn optionalString(self: BundleReader, index: u32) DecodeError!?[]const u8 {
        if (index == 0) return null;
        return try self.string(index);
    }

    /// Decodes the ErrorMessage at `index` (msg, count, src_loc, notes_len,
    /// then notes_len message indices) and its notes.
    fn message(self: *BundleReader, allocator: Allocator, index: u32, severity: []const u8, depth: usize) (Allocator.Error || DecodeError)!Diagnostic {
        if (self.remaining == 0) return error.Malformed;
        self.remaining -= 1;
        const msg = try self.string(try self.word(index));
        const count = try self.word(@as(usize, index) + 1);
        const src_loc = try self.word(@as(usize, index) + 2);
        const notes_len = try self.word(@as(usize, index) + 3);
        var diagnostic: Diagnostic = .{ .line = .{ .severity = severity, .message = msg, .raw = "" }, .count = @max(count, 1) };
        if (src_loc != 0) {
            const path = try self.string(try self.word(src_loc));
            const line = try self.word(@as(usize, src_loc) + 1);
            const column = try self.word(@as(usize, src_loc) + 2);
            diagnostic.line.path = path;
            diagnostic.line.line = @as(i64, line) + 1;
            diagnostic.line.column = @as(i64, column) + 1;
            diagnostic.source_line = try self.optionalString(try self.word(@as(usize, src_loc) + 6));
            const trace_len = try self.word(@as(usize, src_loc) + 7);
            diagnostic.reference_trace = try self.references(allocator, @as(usize, src_loc) + 8, trace_len);
            // `line` and `column` are zero-based u32 words read from the bundle; widen
            // before adding so 0xFFFFFFFF cannot overflow.
            diagnostic.line.raw = try std.fmt.allocPrint(allocator, "{s}:{d}:{d}: {s}: {s}", .{ path, @as(u64, line) + 1, @as(u64, column) + 1, severity, msg });
        } else {
            diagnostic.line.raw = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ severity, msg });
        }
        if (notes_len > 0 and depth < max_note_depth) {
            if (notes_len > max_messages) return error.Malformed;
            const notes = try allocator.alloc(Diagnostic, notes_len);
            for (notes, 0..) |*note, i| {
                const note_index = try self.word(@as(usize, index) + 4 + i);
                note.* = try self.message(allocator, note_index, "note", depth + 1);
            }
            diagnostic.notes = notes;
        }
        return diagnostic;
    }

    /// Decodes `len` ReferenceTrace pairs (decl_name, src_loc) from `start`.
    fn references(self: BundleReader, allocator: Allocator, start: usize, len: u32) (Allocator.Error || DecodeError)![]const Reference {
        if (len == 0) return &.{};
        const kept = @min(len, max_references);
        const out = try allocator.alloc(Reference, kept);
        for (out, 0..) |*reference, i| {
            const decl = try self.word(start + 2 * i);
            const loc = try self.word(start + 2 * i + 1);
            if (loc == 0) {
                // The closing entry: decl_name counts hidden references (0: "remaining hidden").
                reference.* = .{ .decl_name = "", .hidden = decl };
                continue;
            }
            reference.* = .{
                .decl_name = try self.string(decl),
                .path = try self.string(try self.word(loc)),
                .line = @as(i64, try self.word(@as(usize, loc) + 1)) + 1,
                .column = @as(i64, try self.word(@as(usize, loc) + 2)) + 1,
            };
        }
        return out;
    }
};

/// Renders diagnostics in the compiler's plain-text layout (location line,
/// source line, notes), so text-based tooling reads them the same way as
/// `zig build` stderr. Caller owns the bytes.
pub fn renderText(allocator: Allocator, items: []const Diagnostic) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (items) |item| renderOne(&out.writer, item, 0) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn renderOne(writer: *std.Io.Writer, item: Diagnostic, indent: usize) std.Io.Writer.Error!void {
    try writer.splatByteAll(' ', indent);
    try writer.writeAll(item.line.raw);
    if (item.count > 1) try writer.print(" ({d} times)", .{item.count});
    try writer.writeByte('\n');
    if (item.source_line) |source| {
        try writer.splatByteAll(' ', indent);
        try writer.print("{s}\n", .{source});
    }
    for (item.notes) |note| try renderOne(writer, note, indent);
}
