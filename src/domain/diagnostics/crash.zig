//! Crash-triage helpers: classify sanitizer family and failure kind from raw
//! crash transcript text, and extract the first panic message when present.
//! The classifiers are pure text scanners that do not allocate;
//! `normalizeVolatileText` returns an owned copy.

const std = @import("std");

/// Sanitizer family detected from crash or test output.
pub const Sanitizer = enum {
    asan,
    ubsan,
    tsan,
    msan,
    unknown,

    /// Returns the serialized sanitizer token.
    pub fn name(self: Sanitizer) []const u8 {
        return @tagName(self);
    }
};

/// Broad failure class used for crash triage.
pub const FailureKind = enum {
    use_after_free,
    bounds,
    data_race,
    panic,
    leak,
    segfault,
    /// An error returned from `main` or a test, with its error return trace.
    error_return_trace,
    unknown,

    /// Returns the serialized failure-kind token.
    pub fn name(self: FailureKind) []const u8 {
        return @tagName(self);
    }
};

/// Classifies sanitizer output by recognizable tool markers.
pub fn classifySanitizer(text: []const u8) Sanitizer {
    if (containsAny(text, &.{ "AddressSanitizer", "heap-use-after-free", "stack-buffer-overflow" })) return .asan;
    if (containsAny(text, &.{ "UndefinedBehaviorSanitizer", "runtime error:" })) return .ubsan;
    if (containsAny(text, &.{ "ThreadSanitizer", "data race" })) return .tsan;
    if (containsAny(text, &.{ "MemorySanitizer", "use-of-uninitialized-value" })) return .msan;
    return .unknown;
}

/// Classifies a crash transcript into the highest-priority known failure kind.
/// Priority order is fixed: use_after_free > bounds > data_race > panic > leak >
/// segfault > error_return_trace.
/// Returns .unknown when no recognized marker is found.
pub fn classifyFailure(text: []const u8) FailureKind {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (containsAny(text, &.{ "heap-use-after-free", "use after free" })) return .use_after_free;
    if (containsAny(text, &.{ "stack-buffer-overflow", "heap-buffer-overflow", "index out of bounds" })) return .bounds;
    if (containsAny(text, &.{ "data race", "ThreadSanitizer" })) return .data_race;
    if (panicLine(text) != null or containsAny(text, &.{ "thread panic", "reached unreachable" })) return .panic;
    if (hasLeakMarker(text)) return .leak;
    // Zig prints "Segmentation fault at address 0x..."; other tools vary the case.
    if (containsAnyIgnoreCase(text, &.{ "SIGSEGV", "segmentation fault", "access violation" })) return .segfault;
    if (hasErrorReturnTrace(text)) return .error_return_trace;
    return .unknown;
}

/// Extracts the message of a Zig-style crash when present: the text after
/// `panic:` (bare or on a `thread <id> panic:` line), the whole fault line
/// Zig prints for a signal (`Segmentation fault at address 0x0`), or, for an
/// error return trace, its header line (`error: Whoops` from `main`, or the
/// test runner's `... FAIL (Boom)` line).
/// Returns a borrowed slice into `text`; the caller must not free it.
/// Returns null when none is found.
pub fn panicMessage(text: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (panicLine(text)) |message| return message;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (isFaultLine(line)) return line;
    }
    return errorReturnHeader(text);
}

/// Message of the first `panic:` or `thread <id> panic:` line.
fn panicLine(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "panic:")) return std.mem.trim(u8, line["panic:".len..], " \t");
        if (std.mem.startsWith(u8, line, "thread")) {
            if (std.mem.indexOf(u8, line, "panic:")) |idx| return std.mem.trim(u8, line[idx + "panic:".len ..], " \t");
        }
    }
    return null;
}

/// Fault headers printed by Zig's signal handler in place of a panic line.
fn isFaultLine(line: []const u8) bool {
    const at_address = std.mem.indexOf(u8, line, " at address 0x") orelse return false;
    const fault = line[0..at_address];
    for ([_][]const u8{ "Segmentation fault", "Illegal instruction", "Bus error", "Arithmetic exception" }) |name| {
        if (std.mem.eql(u8, fault, name)) return true;
    }
    return false;
}

fn hasLeakMarker(text: []const u8) bool {
    // Sanitizer and valgrind wording, then Zig's allocators and test runner:
    // "[SafeAllocator] (err): leaked [addr: ...]", "memory address 0x... leaked:",
    // "1 tests leaked memory.".
    if (containsAny(text, &.{ "leak:", "definitely lost", "leaked [", " leaked:", "leaked memory" })) return true;
    const detected_idx = std.mem.indexOf(u8, text, "detected") orelse return false;
    return std.mem.indexOf(u8, text[detected_idx..], "leak") != null;
}

/// True when `text` holds an error return trace (see `errorReturnHeader`).
fn hasErrorReturnTrace(text: []const u8) bool {
    return errorReturnHeader(text) != null;
}

/// The first `error: Name` line (an error returned from `main`) or test
/// runner `FAIL (Name)` line that is directly followed by a Zig stack frame.
fn errorReturnHeader(text: []const u8) ?[]const u8 {
    var header: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (header) |found| if (isZigFrameLine(line)) return found;
        const is_header = std.mem.startsWith(u8, line, "error: ") or std.mem.indexOf(u8, line, "FAIL (") != null;
        header = if (is_header) line else null;
    }
    return null;
}

/// True for a line shaped like a Zig stack-trace frame,
/// `path:line:column: 0xADDRESS in SYMBOL (module)`. `stacktrace.parseZigFrame`
/// splits such lines; this module keeps its own shape check because the fuzz
/// build compiles `crash.zig` and `stacktrace.zig` as separate modules, and a
/// file may belong to only one module.
fn isZigFrameLine(line: []const u8) bool {
    // The trailing `(module)` is the same for every `: 0x` candidate, so it is
    // located once per line; that keeps the check linear in the line length.
    if (!std.mem.endsWith(u8, line, ")")) return false;
    const module_open = std.mem.lastIndexOf(u8, line, " (") orelse return false;
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, line[0..module_open], search_from, ": 0x")) |idx| {
        search_from = idx + 1;
        if (!endsWithLineColumn(line[0..idx])) continue;
        const digits = hexRunLength(line, idx + ": 0x".len);
        if (digits == 0) continue;
        const rest_start = idx + ": 0x".len + digits;
        if (std.mem.startsWith(u8, line[rest_start..], " in ") and module_open >= rest_start) return true;
    }
    return false;
}

/// True when `text` ends in `:line:column`, each a number or `?`.
fn endsWithLineColumn(text: []const u8) bool {
    const column_sep = std.mem.lastIndexOfScalar(u8, text, ':') orelse return false;
    const line_sep = std.mem.lastIndexOfScalar(u8, text[0..column_sep], ':') orelse return false;
    return line_sep > 0 and isLineOrColumn(text[line_sep + 1 .. column_sep]) and isLineOrColumn(text[column_sep + 1 ..]);
}

fn isLineOrColumn(text: []const u8) bool {
    if (std.mem.eql(u8, text, "?")) return true;
    return text.len > 0 and digitRunLength(text, 0) == text.len;
}

/// Returns `text` with the parts that change between runs of the same crash
/// replaced by fixed placeholders: thread ids on `thread <id> panic` lines,
/// `0x` addresses, allocator `addr: <hex>` values, and sanitizer `==<pid>==`
/// prefixes. Two captures of one crash normalize to the same bytes, so a digest
/// of the result identifies the crash rather than the run. Caller owns the result.
pub fn normalizeVolatileText(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const rest = text[i..];
        const at_line_start = i == 0 or text[i - 1] == '\n';
        if (at_line_start and std.mem.startsWith(u8, rest, "thread ")) {
            const digits = digitRunLength(rest, "thread ".len);
            if (digits > 0 and std.mem.startsWith(u8, rest["thread ".len + digits ..], " panic")) {
                try out.appendSlice(allocator, "thread N");
                i += "thread ".len + digits;
                continue;
            }
        }
        if (at_line_start and std.mem.startsWith(u8, rest, "==")) {
            const digits = digitRunLength(rest, 2);
            if (digits > 0 and std.mem.startsWith(u8, rest[2 + digits ..], "==")) {
                try out.appendSlice(allocator, "==N==");
                i += 2 + digits + 2;
                continue;
            }
        }
        if (std.mem.startsWith(u8, rest, "0x") and (i == 0 or !std.ascii.isAlphanumeric(text[i - 1]))) {
            const digits = hexRunLength(rest, 2);
            if (digits > 0) {
                try out.appendSlice(allocator, "0xN");
                i += 2 + digits;
                continue;
            }
        }
        if (std.mem.startsWith(u8, rest, "addr: ")) {
            const digits = hexRunLength(rest, "addr: ".len);
            if (digits > 0) {
                try out.appendSlice(allocator, "addr: N");
                i += "addr: ".len + digits;
                continue;
            }
        }
        try out.append(allocator, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn digitRunLength(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return end - start;
}

fn hexRunLength(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len and std.ascii.isHex(text[end])) end += 1;
    return end - start;
}

/// Returns whether any marker appears in the supplied text, ignoring ASCII case.
pub fn containsAnyIgnoreCase(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (std.ascii.findIgnoreCase(haystack, needle) != null) return true;
    return false;
}

/// Returns whether any marker appears in the supplied text.
pub fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    return false;
}
