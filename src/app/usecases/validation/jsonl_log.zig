//! Appends to the JSONL files that validation keeps in the workspace: the
//! run history and the project memory. The workspace store can only replace
//! a whole file, so an append is a bounded read followed by a rewrite. This
//! module keeps that rewrite from losing records: only a missing file counts
//! as empty, and when the file would outgrow its bound the oldest lines move
//! to a new archive file before the live file is rewritten.
const std = @import("std");

const ports = @import("../../ports.zig");
const usecase_support = @import("../usecase_support.zig");

/// Most nesting levels of one record; see `usecase_support.max_record_depth`.
pub const max_record_depth = usecase_support.max_record_depth;

/// Size bounds of one JSONL file.
pub const Limits = struct {
    /// Most bytes the live file may hold. Reads use the same bound, so a file
    /// this module wrote can always be read back.
    max_bytes: usize,
    /// Most bytes a rotation leaves in the live file, the new record included.
    retain_bytes: usize,
};

/// What a bounded read of the live file found.
pub const Existing = union(enum) {
    /// The file does not exist: an empty log.
    absent,
    /// The file's bytes, owned by the allocator passed to `readExisting`.
    present: []const u8,
    /// The file could not be read. Its content is unknown, so it must not be
    /// rewritten.
    unreadable: ports.PortError,

    /// Frees the bytes of a `present` file.
    pub fn deinit(self: *Existing, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .present => |owned| allocator.free(owned),
            .absent, .unreadable => {},
        }
        self.* = undefined;
    }

    /// The file's bytes, empty unless the file was read.
    pub fn bytes(self: Existing) []const u8 {
        return switch (self) {
            .present => |owned| owned,
            .absent, .unreadable => "",
        };
    }
};

/// Reads the live file for an append. Only `FileNotFound`/`NotFound` mean an
/// empty log; every other read error, including a file larger than
/// `max_bytes`, is returned as `unreadable`.
pub fn readExisting(
    allocator: std.mem.Allocator,
    store: ports.WorkspaceStore,
    path: []const u8,
    max_bytes: usize,
    provenance: []const u8,
) error{OutOfMemory}!Existing {
    const read_result = store.read(allocator, .{
        .path = path,
        .max_bytes = max_bytes,
        .provenance = provenance,
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotFound => return .absent,
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .unreadable = err },
    };
    if (read_result.owns_bytes) return .{ .present = read_result.bytes };
    return .{ .present = try allocator.dupe(u8, read_result.bytes) };
}

/// The oldest lines that leave the live file and the lines that stay.
pub const Split = struct {
    archived: []const u8,
    retained: []const u8,
};

/// Decides which part of `existing` stays in the live file when a record of
/// `record_len` bytes (its newline included) is appended. Nothing is archived
/// while the result fits `limits.max_bytes`. Otherwise the cut falls on a
/// line boundary so that the retained lines plus the record fit
/// `limits.retain_bytes`; a file without such a boundary is archived whole.
pub fn split(existing: []const u8, record_len: usize, limits: Limits) Split {
    const tail_len = separatorLen(existing) + record_len;
    if (existing.len + tail_len <= limits.max_bytes) return .{ .archived = "", .retained = existing };
    const whole: Split = .{ .archived = existing, .retained = "" };
    if (tail_len >= limits.retain_bytes) return whole;
    const keep = limits.retain_bytes - tail_len;
    if (existing.len <= keep) return whole;
    // A retained line starts right after a newline at or past this offset.
    const earliest = existing.len - keep;
    const newline = std.mem.indexOfScalarPos(u8, existing, earliest - 1, '\n') orelse return whole;
    return .{ .archived = existing[0 .. newline + 1], .retained = existing[newline + 1 ..] };
}

/// One byte when `bytes` needs a newline before the next record.
fn separatorLen(bytes: []const u8) usize {
    return @intFromBool(bytes.len > 0 and bytes[bytes.len - 1] != '\n');
}

/// A rotation that an append performed.
pub const Rotation = struct {
    /// Workspace path of the new archive file; allocator-owned.
    archive_path: []const u8,
    archived_bytes: usize,
    /// Bytes of older records left in the live file ahead of the new one.
    retained_bytes: usize,

    /// Frees the archive path.
    pub fn deinit(self: *Rotation, allocator: std.mem.Allocator) void {
        allocator.free(self.archive_path);
        self.* = undefined;
    }
};

/// One append to a JSONL file.
pub const AppendRequest = struct {
    path: []const u8,
    /// Bytes of the live file as `readExisting` returned them.
    existing: []const u8,
    /// One JSON document on one line, without the trailing newline.
    record: []const u8,
    limits: Limits,
    /// Time stamp that names the archive file if the append rotates.
    stamp_ms: i64,
    provenance: []const u8,
};

/// Archive names tried for one rotation before it gives up.
const archive_name_attempts: usize = 8;

/// Writes `existing` followed by `record` to `request.path`. When that would
/// exceed `limits.max_bytes`, the oldest lines are first written to a new
/// archive file next to it; the result then describes the rotation and its
/// `archive_path` is owned by the caller. The archive is written before the
/// live file and never over an existing file, so a failed write leaves every
/// earlier record in at least one file. A record that cannot fit the live
/// file on its own fails with `error.OutputLimitExceeded` before any write.
pub fn append(
    allocator: std.mem.Allocator,
    store: ports.WorkspaceStore,
    request: AppendRequest,
) ports.PortError!?Rotation {
    const record_len = request.record.len + 1;
    if (record_len > request.limits.max_bytes) return error.OutputLimitExceeded;
    const parts = split(request.existing, record_len, request.limits);

    var live: std.ArrayList(u8) = .empty;
    defer live.deinit(allocator);
    try live.ensureTotalCapacityPrecise(allocator, parts.retained.len + 1 + record_len);
    live.appendSliceAssumeCapacity(parts.retained);
    if (separatorLen(parts.retained) == 1) live.appendAssumeCapacity('\n');
    live.appendSliceAssumeCapacity(request.record);
    live.appendAssumeCapacity('\n');

    var rotation: ?Rotation = null;
    errdefer if (rotation) |*rotated| rotated.deinit(allocator);
    if (parts.archived.len > 0) {
        const archive_path = try unusedArchivePath(allocator, store, request.path, request.stamp_ms);
        rotation = .{
            .archive_path = archive_path,
            .archived_bytes = parts.archived.len,
            .retained_bytes = parts.retained.len,
        };
        try writeArchive(allocator, store, archive_path, parts.archived, request.provenance);
    }
    _ = try store.write(.{
        .path = request.path,
        .bytes = live.items,
        .create_parent_dirs = true,
        .replace_existing = true,
        .provenance = request.provenance,
    });
    return rotation;
}

/// Writes the archived lines, ending the file with a newline.
fn writeArchive(
    allocator: std.mem.Allocator,
    store: ports.WorkspaceStore,
    archive_path: []const u8,
    archived: []const u8,
    provenance: []const u8,
) ports.PortError!void {
    if (separatorLen(archived) == 0) {
        _ = try store.write(.{ .path = archive_path, .bytes = archived, .provenance = provenance });
        return;
    }
    const terminated = try allocator.alloc(u8, archived.len + 1);
    defer allocator.free(terminated);
    @memcpy(terminated[0..archived.len], archived);
    terminated[archived.len] = '\n';
    _ = try store.write(.{ .path = archive_path, .bytes = terminated, .provenance = provenance });
}

/// Returns an allocator-owned archive path that no file occupies yet. A
/// candidate that answers the probe with anything but "not found" is taken:
/// an archive from the same millisecond, or a file that is there but too
/// large or not readable. The next name is tried instead, so a collision
/// does not fail the rotation. Errors about the path itself (outside the
/// workspace, refused by the platform) would repeat for every name and are
/// returned at once.
fn unusedArchivePath(
    allocator: std.mem.Allocator,
    store: ports.WorkspaceStore,
    path: []const u8,
    stamp_ms: i64,
) ports.PortError![]const u8 {
    var attempt: usize = 0;
    while (attempt < archive_name_attempts) : (attempt += 1) {
        const candidate = try archivePath(allocator, path, stamp_ms, attempt);
        if (store.read(allocator, .{
            .path = candidate,
            .max_bytes = 0,
            .provenance = "jsonl log archive probe",
        })) |probe| {
            probe.deinit(allocator);
        } else |err| switch (err) {
            error.FileNotFound, error.NotFound => return candidate,
            error.OutOfMemory, error.PathOutsideWorkspace, error.EmptyPath, error.UnsafeWindowsPath, error.ProtectedSourcePath => {
                allocator.free(candidate);
                return err;
            },
            else => {},
        }
        allocator.free(candidate);
    }
    return error.AlreadyExists;
}

/// Names the archive for `path`: the time stamp goes before the extension
/// (`history.jsonl` becomes `history.1700000000000.jsonl`), and later
/// attempts add `-1`, `-2`, and so on. Returns an allocator-owned path.
pub fn archivePath(allocator: std.mem.Allocator, path: []const u8, stamp_ms: i64, attempt: usize) error{OutOfMemory}![]const u8 {
    const name_start = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |separator| separator + 1 else 0;
    const dot = std.mem.lastIndexOfScalar(u8, path[name_start..], '.');
    // A leading dot starts a hidden file's name, not an extension.
    const stem_end = if (dot) |offset| (if (offset > 0) name_start + offset else path.len) else path.len;
    const stamp: u64 = @intCast(@max(0, stamp_ms));
    if (attempt == 0) return std.fmt.allocPrint(allocator, "{s}.{d}{s}", .{ path[0..stem_end], stamp, path[stem_end..] });
    return std.fmt.allocPrint(allocator, "{s}.{d}-{d}{s}", .{ path[0..stem_end], stamp, attempt, path[stem_end..] });
}

/// JSON documents of one JSONL text, oldest first, with the lines that are
/// not a JSON object counted instead of failing the read.
pub const Lines = struct {
    /// Lines that parse as a JSON object, in file order; slices of the text.
    records: []const []const u8,
    /// Non-empty lines that are not a JSON object within `max_record_depth`.
    malformed: usize,

    /// Frees the record list (not the text it points into).
    pub fn deinit(self: *Lines, allocator: std.mem.Allocator) void {
        allocator.free(self.records);
        self.* = undefined;
    }

    /// The newest `limit` records, oldest first.
    pub fn newest(self: Lines, limit: usize) []const []const u8 {
        if (self.records.len <= limit) return self.records;
        return self.records[self.records.len - limit ..];
    }
};

/// Splits JSONL `text` into its records. A torn or foreign line, or one
/// nested deeper than `max_record_depth`, is skipped and counted, so one bad
/// line does not hide the rest of the file.
pub fn scanLines(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Lines {
    var records: std.ArrayList([]const u8) = .empty;
    errdefer records.deinit(allocator);
    var malformed: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (try isJsonObject(allocator, line)) {
            try records.append(allocator, line);
        } else {
            malformed += 1;
        }
    }
    return .{ .records = try records.toOwnedSlice(allocator), .malformed = malformed };
}

/// Reports whether `line` is one complete JSON object nested at most
/// `max_record_depth` levels deep. A deeper line is malformed: std.json would
/// parse it, but the helpers that clone and serialize records recurse once
/// per level. The check walks tokens (one bit per open container) and builds
/// nothing, so it is safe on a line of any depth.
fn isJsonObject(allocator: std.mem.Allocator, line: []const u8) error{OutOfMemory}!bool {
    if (line[0] != '{') return false;
    var scanner = std.json.Scanner.initCompleteInput(allocator, line);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        switch (token) {
            .object_begin, .array_begin => if (scanner.stackHeight() > max_record_depth) return false,
            .end_of_document => return true,
            else => {},
        }
    }
}
