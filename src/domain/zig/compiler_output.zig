//! Zig compiler output parsing: line-level diagnostic normalization and coarse
//! triage classification. All functions operate on borrowed slices; no
//! allocation occurs and returned fields borrow from the input line.
const std = @import("std");

/// Normalized view of one compiler or test-runner diagnostic line.
///
/// All slice fields borrow from the original input; no allocation is performed.
/// `path`, `line`, and `column` are null for global diagnostics such as
/// `error: unable to load 'missing.zig'` that carry no file location.
/// `raw` always equals the full original input line.
pub const CompilerLine = struct {
    severity: []const u8,
    path: ?[]const u8 = null,
    line: ?i64 = null,
    column: ?i64 = null,
    message: []const u8,
    raw: []const u8,
};

/// Returns the diagnostic on one line of compiler output, or null for lines
/// that are not diagnostics: build summaries, source echoes, caret lines, and
/// the compiler's own closing summary lines (see `isSummaryLine`).
///
/// A located diagnostic is `path:line:column: severity: message` starting at
/// column 0; a global diagnostic is `error: `, `warning: `, or `note: ` at
/// column 0. Zig prints the offending source line and a caret line under each
/// located diagnostic, and that source text is free to contain `: error: `, so
/// a severity marker that does not follow a valid location is not a
/// diagnostic.
pub fn parseCompilerLine(line: []const u8) ?CompilerLine {
    if (parseLocated(line)) |parsed| return parsed;
    if (isSummaryLine(line)) return null;
    if (std.mem.startsWith(u8, line, "error: ")) return .{ .severity = "error", .message = line["error: ".len..], .raw = line };
    if (std.mem.startsWith(u8, line, "warning: ")) return .{ .severity = "warning", .message = line["warning: ".len..], .raw = line };
    if (std.mem.startsWith(u8, line, "note: ")) return .{ .severity = "note", .message = line["note: ".len..], .raw = line };
    return null;
}

/// Parses `path:line:column: severity: message` for one severity. Returns null
/// unless the line starts at column 0, the first severity marker on the line
/// is this severity, and the text before it is a `path:line:column` location.
pub fn parseLocatedCompilerLine(line: []const u8, severity: []const u8) ?CompilerLine {
    const parsed = parseLocated(line) orelse return null;
    if (!std.mem.eql(u8, parsed.severity, severity)) return null;
    return parsed;
}

/// True for the lines Zig prints to close a failed compile or command rather
/// than to report a diagnostic: `error: 3 compilation errors` and
/// `error: the following command failed with 3 compilation errors:` (also the
/// `build command`, `test command`, `exited with`, and `terminated` forms).
/// Counting them would report one compile error as two.
pub fn isSummaryLine(line: []const u8) bool {
    const message = if (std.mem.startsWith(u8, line, "error: ")) line["error: ".len..] else return false;
    if (std.mem.startsWith(u8, message, "the following ") and std.mem.indexOf(u8, message, "command") != null) return true;
    var digits: usize = 0;
    while (digits < message.len and std.ascii.isDigit(message[digits])) digits += 1;
    if (digits == 0) return false;
    const rest = message[digits..];
    return std.mem.eql(u8, rest, " compilation errors") or std.mem.eql(u8, rest, " compilation error");
}

/// True when `zig ast-check <file>` reports this diagnostic by itself: it comes
/// from the parser or from AstGen, which need one file and no build graph.
/// Type errors, `@compileError`, and anything else found by semantic analysis
/// pass `ast-check`, so a suggestion to run it for them would report success
/// on a broken tree. The list is a conservative allowlist of message openings.
pub fn astCheckReproduces(message: []const u8) bool {
    const openings = [_][]const u8{
        "use of undeclared identifier",
        "unused ",
        "local variable is never mutated",
        "pointless discard of ",
        "redeclaration of ",
        "invalid token",
        "expected ';' after",
        "expected ',' after",
        "expected expression, found",
        "expected statement, found",
        "expected type expression, found",
    };
    for (openings) |opening| {
        if (std.mem.startsWith(u8, message, opening)) return true;
    }
    return false;
}

const severities = [_][]const u8{ "error", "warning", "note" };

/// The located form, anchored at column 0. Only the first severity marker on
/// the line is considered: a later one belongs to the message.
fn parseLocated(line: []const u8) ?CompilerLine {
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return null;
    var best_pos: usize = line.len;
    var best_severity: []const u8 = "";
    var best_token_len: usize = 0;
    for (severities) |severity| {
        var token_buf: [16]u8 = undefined;
        const token = std.fmt.bufPrint(&token_buf, ": {s}: ", .{severity}) catch continue;
        const pos = std.mem.indexOf(u8, line, token) orelse continue;
        if (pos < best_pos) {
            best_pos = pos;
            best_severity = severity;
            best_token_len = token.len;
        }
    }
    if (best_token_len == 0) return null;
    const prefix = line[0..best_pos];
    // Split from the right so a Windows drive letter (`C:\src\a.zig:3:5`)
    // stays in the path.
    const col_sep = std.mem.lastIndexOfScalar(u8, prefix, ':') orelse return null;
    const line_prefix = prefix[0..col_sep];
    const line_sep = std.mem.lastIndexOfScalar(u8, line_prefix, ':') orelse return null;
    const path = line_prefix[0..line_sep];
    if (path.len == 0) return null;
    const line_no = parseLocationNumber(line_prefix[line_sep + 1 ..]) orelse return null;
    const col_no = parseLocationNumber(prefix[col_sep + 1 ..]) orelse return null;
    return .{
        .severity = best_severity,
        .path = path,
        .line = line_no,
        .column = col_no,
        .message = line[best_pos + best_token_len ..],
        .raw = line,
    };
}

/// Digits only: `parseInt` also accepts a sign and `_` separators.
fn parseLocationNumber(text: []const u8) ?i64 {
    if (text.len == 0) return null;
    for (text) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
    }
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// Classifies a compiler diagnostic message into a coarse triage category.
///
/// Categories are stable tokens used in structured MCP results. The function
/// applies heuristics in order of specificity; `compiler_error` is the catch-all
/// when no keyword matches. Returns a borrowed static string literal.
pub fn classifyDiagnosticMessage(message: []const u8) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (std.mem.indexOf(u8, message, "expected type") != null) return "type_mismatch";
    if (std.mem.indexOf(u8, message, "expected ") != null and std.mem.indexOf(u8, message, "found ") != null) return "syntax_or_type_mismatch";
    if (std.mem.indexOf(u8, message, "expected ") != null) return "syntax_error";
    if (std.mem.indexOf(u8, message, "use of undeclared identifier") != null) return "undeclared_identifier";
    if (std.mem.indexOf(u8, message, "no field named") != null) return "missing_field";
    if (std.mem.indexOf(u8, message, "unable to load") != null or std.mem.indexOf(u8, message, "FileNotFound") != null) return "missing_file_or_import";
    if (std.mem.indexOf(u8, message, "unused") != null) return "unused_code";
    if (std.mem.indexOf(u8, message, "invalid token") != null) return "syntax_error";
    return "compiler_error";
}
