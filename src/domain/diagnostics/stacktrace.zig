//! Stacktrace parser: extracts structured frame data from raw crash transcripts.
//! Frame text slices borrow from the original transcript; only the frames slice itself
//! is owned — call ParsedFrames.deinit to release it.

const std = @import("std");

/// Borrowed stack frame slices extracted from a crash transcript line.
pub const Frame = struct {
    index: usize,
    raw: []const u8,
    symbol: []const u8,
    location: []const u8,
};

/// Owned frame list; frame text slices borrow from the original transcript.
pub const ParsedFrames = struct {
    frames: []Frame,
    count: usize,

    /// Frees only the frame slice; individual frame fields are borrowed.
    pub fn deinit(self: *ParsedFrames, allocator: std.mem.Allocator) void {
        allocator.free(self.frames);
        self.* = undefined;
    }

    /// Returns the first retained frame, if any.
    pub fn top(self: ParsedFrames) ?Frame {
        if (self.frames.len == 0) return null;
        return self.frames[0];
    }
};

/// Parses up to `limit` frames from `text` and returns a ParsedFrames whose
/// `frames` slice is caller-owned (free via deinit) and whose `count` reflects
/// all frame-like lines seen, even those beyond the limit.
/// Symbol and location slices borrow from `text` and must outlive the result.
pub fn parseFrames(allocator: std.mem.Allocator, text: []const u8, limit: usize) !ParsedFrames {
    var frames = std.ArrayList(Frame).empty;
    // frames_owned guards the deferred cleanup: flipped to false once ownership
    // is transferred via toOwnedSlice so the defer becomes a no-op.
    var frames_owned = true;
    defer if (frames_owned) frames.deinit(allocator);

    var count: usize = 0;
    // Zig prints the source line and a caret line under each frame; those are
    // context, not frames, whatever words they happen to contain.
    var context_lines: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (parseZigFrame(line) != null) {
            context_lines = 2;
        } else if (context_lines > 0) {
            context_lines -= 1;
            continue;
        } else if (!looksLikeFrame(line)) continue;
        count += 1;
        if (frames.items.len >= limit) continue;
        try frames.append(allocator, .{
            .index = count - 1,
            .raw = line,
            .symbol = frameSymbol(line),
            .location = frameLocation(line),
        });
    }

    const owned_frames = try frames.toOwnedSlice(allocator);
    frames_owned = false;
    return .{ .frames = owned_frames, .count = count };
}

/// Heuristically detects common Zig, LLDB, and symbolized frame lines.
/// Matches: GDB-style `#N`, LLDB `frame #N`, ` in ` / ` at ` presence, and `:0x` addresses.
/// This is a best-effort heuristic; false positives are possible on unusual output.
pub fn looksLikeFrame(line: []const u8) bool {
    if (line.len == 0) return false;
    if (parseZigFrame(line) != null) return true;
    // "Segmentation fault at address 0x0" and its siblings head a Zig crash
    // report; they name the fault, not a frame.
    if (std.mem.indexOf(u8, line, " at address 0x") != null) return false;
    return std.mem.startsWith(u8, line, "#") or
        std.mem.startsWith(u8, line, "frame #") or
        std.mem.indexOf(u8, line, " in ") != null or
        std.mem.indexOf(u8, line, " at ") != null or
        std.mem.indexOf(u8, line, ":0x") != null;
}

/// Extracts the best-effort symbol name from a frame line.
/// Returns a borrowed slice of `line`; returns "unknown" when no known pattern matches.
/// Prefers ` in <name>` (GDB/sanitizer output) over backtick-quoted LLDB symbols.
pub fn frameSymbol(line: []const u8) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (parseZigFrame(line)) |frame| return frame.symbol;
    if (std.mem.indexOf(u8, line, " in ")) |idx| {
        const rest = line[idx + 4 ..];
        const end = std.mem.indexOfAny(u8, rest, " (") orelse rest.len;
        return std.mem.trim(u8, rest[0..end], " \t");
    }
    if (std.mem.indexOf(u8, line, "`")) |tick| {
        const rest = line[tick + 1 ..];
        const end = std.mem.indexOfAny(u8, rest, " +") orelse rest.len;
        return std.mem.trim(u8, rest[0..end], " \t");
    }
    return "unknown";
}

/// Extracts the best-effort source or binary location from a frame line.
/// Returns the text after ` at ` when present, or the segment before the last
/// colon as a binary-address fallback. Returns "" when neither pattern matches.
/// Result is a borrowed slice of `line`.
pub fn frameLocation(line: []const u8) []const u8 {
    if (parseZigFrame(line)) |frame| return frame.location;
    if (std.mem.indexOf(u8, line, " at ")) |idx| return std.mem.trim(u8, line[idx + 4 ..], " \t");
    if (std.mem.lastIndexOfScalar(u8, line, ':')) |idx| if (idx > 0) return std.mem.trim(u8, line[0..idx], " \t");
    return "";
}

/// Borrowed parts of one frame line as Zig's own stack traces print it:
/// `path:line:column: 0xADDRESS in SYMBOL (module)`.
pub const ZigFrame = struct {
    /// `path:line:column`, without the address.
    location: []const u8,
    /// `0x`-prefixed address.
    address: []const u8,
    /// Everything between ` in ` and the trailing module, so test names with
    /// spaces and colons (`test.fails: expectEqual`) stay whole.
    symbol: []const u8,
    module: []const u8,
};

/// Splits a Zig stack-trace frame line, or returns null for any other line.
/// Unknown debug info (`???:?:?: 0x1 in ??? (libc.so.6)`) is accepted.
/// Linear in the line length: the trailing `(module)` is located once per
/// line, not once per `: 0x` candidate.
pub fn parseZigFrame(line: []const u8) ?ZigFrame {
    const marker = ": 0x";
    if (line.len == 0 or line[line.len - 1] != ')') return null;
    // Every candidate's module is the line's last ` (`, so only `: 0x`
    // occurrences before it can start a frame.
    const module_open = std.mem.lastIndexOf(u8, line, " (") orelse return null;
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, line[0..module_open], search_from, marker)) |idx| {
        search_from = idx + 1;
        const location = line[0..idx];
        if (!endsWithLineColumn(location)) continue;
        const address_start = idx + 2;
        var address_end = address_start + 2;
        while (address_end < module_open and std.ascii.isHex(line[address_end])) address_end += 1;
        if (address_end == address_start + 2) continue;
        if (!std.mem.startsWith(u8, line[address_end..], " in ")) continue;
        const symbol_start = address_end + " in ".len;
        if (module_open < symbol_start) continue;
        const symbol = std.mem.trim(u8, line[symbol_start..module_open], " \t");
        if (symbol.len == 0) continue;
        return .{
            .location = location,
            .address = line[address_start..address_end],
            .symbol = symbol,
            .module = line[module_open + 2 .. line.len - 1],
        };
    }
    return null;
}

/// True when `text` ends in `:line:column`, each a number or `?`.
fn endsWithLineColumn(text: []const u8) bool {
    const column_sep = std.mem.lastIndexOfScalar(u8, text, ':') orelse return false;
    if (!isLineOrColumn(text[column_sep + 1 ..])) return false;
    const line_sep = std.mem.lastIndexOfScalar(u8, text[0..column_sep], ':') orelse return false;
    return line_sep > 0 and isLineOrColumn(text[line_sep + 1 .. column_sep]);
}

fn isLineOrColumn(text: []const u8) bool {
    if (text.len == 0) return false;
    if (std.mem.eql(u8, text, "?")) return true;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}
