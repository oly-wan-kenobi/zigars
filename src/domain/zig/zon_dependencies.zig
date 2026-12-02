//! Zig 0.16/0.17 build.zig.zon dependency parser and minimal text-preserving
//! editor (both releases accept the same url/path/hash/lazy dependency fields).
//!
//! The parser walks manifest text without executing or importing the build
//! script. Edit operations (`replaceHash`, `addDependency`, `removeDependency`,
//! `upgradeDependency`) return new owned buffers; `Model` borrows the original
//! text and must be re-parsed after each edit. Field values are validated before
//! being inserted to prevent quote or newline injection into the manifest.
const std = @import("std");

/// Stable diagnostic emitted by the build.zig.zon dependency model.
pub const Diagnostic = struct {
    code: []const u8,
    message: []const u8,
    line: usize,

    /// Releases owned diagnostic text.
    pub fn deinit(self: Diagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.code);
        allocator.free(self.message);
    }
};

/// Source span for a string-valued dependency field.
pub const Field = struct {
    value: []const u8,
    value_start: usize,
    value_end: usize,
};

/// One dependency entry borrowed from the original manifest text.
pub const Dependency = struct {
    name: []const u8,
    line: usize,
    entry_start: usize,
    entry_end: usize,
    body_start: usize,
    body_end: usize,
    url: ?Field = null,
    hash: ?Field = null,
    path: ?Field = null,

    /// Classifies this entry using the fields supported by Zig 0.16/0.17 dependency literals.
    pub fn kind(self: Dependency) []const u8 {
        if (self.path != null) return "path";
        if (self.url != null) return "url";
        return "unknown";
    }
};

/// Parsed dependency block model. Entry and field slices borrow `text`.
pub const Model = struct {
    text: []const u8,
    dependencies_start: ?usize = null,
    dependencies_end: ?usize = null,
    entries: []Dependency = &.{},
    diagnostics: []Diagnostic = &.{},

    /// Releases owned slices and diagnostics. The source text is caller-owned.
    pub fn deinit(self: *Model, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        for (self.diagnostics) |diag| diag.deinit(allocator);
        allocator.free(self.diagnostics);
        self.* = undefined;
    }

    /// Looks up one dependency by exact manifest key.
    pub fn find(self: Model, name: []const u8) ?Dependency {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }
};

/// Error set for text-preserving dependency edits.
pub const EditError = error{
    MissingDependenciesBlock,
    DependencyNotFound,
    DependencyAlreadyExists,
    UnsupportedDependencyShape,
    MissingUrl,
    InvalidDependencyField,
    OutOfMemory,
};

/// Parses the `.dependencies` block of a Zig 0.16/0.17 build.zig.zon manifest.
///
/// Returns a `Model` whose `entries` and `diagnostics` slices are owned by the
/// caller; `text` is borrowed and must remain valid for the model's lifetime.
/// A missing `.dependencies` block is not a fatal error — it is recorded as a
/// diagnostic so callers can report it without panicking.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Model {
    var entries: std.ArrayList(Dependency) = .empty;
    errdefer entries.deinit(allocator);
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (diagnostics.items) |diag| diag.deinit(allocator);
        diagnostics.deinit(allocator);
    }

    const block = findDependenciesBlock(text) orelse {
        try appendDiagnostic(allocator, &diagnostics, "missing_dependencies", "manifest has no .dependencies = .{ ... } block", 1);
        const owned_entries = try entries.toOwnedSlice(allocator);
        errdefer allocator.free(owned_entries);
        const owned_diagnostics = try diagnostics.toOwnedSlice(allocator);
        errdefer {
            for (owned_diagnostics) |diag| diag.deinit(allocator);
            allocator.free(owned_diagnostics);
        }
        return .{
            .text = text,
            .entries = owned_entries,
            .diagnostics = owned_diagnostics,
        };
    };

    var cursor = block.open_brace + 1;
    while (cursor < block.close_brace) {
        cursor = skipSpaceAndComments(text, cursor, block.close_brace);
        if (cursor >= block.close_brace) break;
        if (text[cursor] != '.') {
            cursor += 1;
            continue;
        }

        const line = lineNumber(text, cursor);
        const parsed_name = parseName(text, cursor) orelse {
            try appendDiagnostic(allocator, &diagnostics, "unsupported_dependency_name", "dependency entry uses an unsupported name literal", line);
            cursor += 1;
            continue;
        };
        var after_name = skipHorizontal(text, parsed_name.end, block.close_brace);
        if (after_name >= block.close_brace or text[after_name] != '=') {
            cursor = parsed_name.end;
            continue;
        }
        after_name = skipHorizontal(text, after_name + 1, block.close_brace);
        if (after_name + 1 >= block.close_brace or text[after_name] != '.' or text[after_name + 1] != '{') {
            try appendDiagnostic(allocator, &diagnostics, "unsupported_dependency_value", "dependency entry is not a direct .{ ... } literal", line);
            cursor = parsed_name.end;
            continue;
        }

        const body_open = after_name + 1;
        const body_close = findMatchingBrace(text, body_open) orelse {
            try appendDiagnostic(allocator, &diagnostics, "unterminated_dependency", "dependency entry literal is not closed", line);
            break;
        };
        if (body_close > block.close_brace) {
            try appendDiagnostic(allocator, &diagnostics, "dependency_outside_block", "dependency entry extends past the dependencies block", line);
            break;
        }

        var entry_end = body_close + 1;
        entry_end = skipHorizontal(text, entry_end, text.len);
        if (entry_end < text.len and text[entry_end] == ',') entry_end += 1;
        while (entry_end < text.len and (text[entry_end] == '\r' or text[entry_end] == '\n')) : (entry_end += 1) {}

        const entry_text = text[cursor .. body_close + 1];
        try entries.append(allocator, .{
            .name = parsed_name.value,
            .line = line,
            .entry_start = cursor,
            .entry_end = entry_end,
            .body_start = body_open,
            .body_end = body_close,
            .url = fieldInEntry(text, cursor, entry_text, ".url"),
            .hash = fieldInEntry(text, cursor, entry_text, ".hash"),
            .path = fieldInEntry(text, cursor, entry_text, ".path"),
        });
        cursor = entry_end;
    }

    const owned_entries = try entries.toOwnedSlice(allocator);
    errdefer allocator.free(owned_entries);
    const owned_diagnostics = try diagnostics.toOwnedSlice(allocator);
    errdefer {
        for (owned_diagnostics) |diag| diag.deinit(allocator);
        allocator.free(owned_diagnostics);
    }
    return .{
        .text = text,
        .dependencies_start = block.open_brace,
        .dependencies_end = block.close_brace,
        .entries = owned_entries,
        .diagnostics = owned_diagnostics,
    };
}

/// Returns a new manifest with the `.hash` field of dependency `name` set to
/// `new_hash`, inserting the field when it is absent.
///
/// `new_hash` must not contain `"`, `\`, control characters, or newlines.
/// Returns `error.UnsupportedDependencyShape` for path dependencies (no URL).
/// The returned buffer is caller-owned; `model.text` is unchanged.
pub fn replaceHash(allocator: std.mem.Allocator, model: Model, name: []const u8, new_hash: []const u8) EditError![]u8 {
    const entry = model.find(name) orelse return error.DependencyNotFound;
    if (entry.url == null or entry.path != null) return error.UnsupportedDependencyShape;
    try requireSafeStringLiteralField(new_hash);
    if (entry.hash) |hash| {
        return replaceRange(allocator, model.text, hash.value_start, hash.value_end, new_hash);
    }
    const insert_at = entry.body_end;
    const indent = try detectFieldIndent(allocator, model.text, entry);
    defer allocator.free(indent);
    const fragment = try std.fmt.allocPrint(allocator, "\n{s}.hash = \"{s}\",", .{ indent, new_hash });
    defer allocator.free(fragment);
    return insertRange(allocator, model.text, insert_at, fragment);
}

/// Inserts a new dependency entry into the `.dependencies` block.
///
/// Exactly one of `url` or `path` must be non-null; supplying both or neither
/// returns `error.UnsupportedDependencyShape`. `name` must match `[A-Za-z_][A-Za-z0-9_]*`.
/// All string values are validated against injection characters before insertion.
/// The returned buffer is caller-owned; `model.text` is unchanged.
pub fn addDependency(
    allocator: std.mem.Allocator,
    model: Model,
    name: []const u8,
    url: ?[]const u8,
    hash: ?[]const u8,
    path: ?[]const u8,
) EditError![]u8 {
    if (model.dependencies_end == null) return error.MissingDependenciesBlock;
    try requireSafeDependencyName(name);
    if (model.find(name) != null) return error.DependencyAlreadyExists;
    if ((url == null and path == null) or (url != null and path != null)) return error.UnsupportedDependencyShape;
    if (url) |dep_url| try requireSafeStringLiteralField(dep_url);
    if (hash) |hash_value| try requireSafeStringLiteralField(hash_value);
    if (path) |dep_path| try requireSafeStringLiteralField(dep_path);
    const indent = try detectBlockIndent(allocator, model.text, model.dependencies_end.?);
    defer allocator.free(indent);
    const fragment = if (url) |dep_url|
        try std.fmt.allocPrint(allocator, "\n{s}.{s} = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ indent, name, dep_url, hash orelse "" })
    else
        try std.fmt.allocPrint(allocator, "\n{s}.{s} = .{{ .path = \"{s}\" }},", .{ indent, name, path.? });
    defer allocator.free(fragment);
    return insertRange(allocator, model.text, model.dependencies_end.?, fragment);
}

/// Returns a new manifest with the named dependency entry deleted.
///
/// The entry span (`entry_start`..`entry_end`) is replaced with an empty
/// string, removing the trailing comma and newline captured during parsing.
/// The returned buffer is caller-owned; `model.text` is unchanged.
pub fn removeDependency(allocator: std.mem.Allocator, model: Model, name: []const u8) EditError![]u8 {
    const entry = model.find(name) orelse return error.DependencyNotFound;
    return replaceRange(allocator, model.text, entry.entry_start, entry.entry_end, "");
}

/// Returns a new manifest with the URL (and optionally hash) of an existing
/// URL dependency updated in place.
///
/// When `new_hash` is non-null the function re-parses the URL-updated text
/// before inserting the hash, so offsets remain valid across both edits.
/// The returned buffer is caller-owned; the intermediate buffer is freed before
/// returning. `model.text` is unchanged.
pub fn upgradeDependency(allocator: std.mem.Allocator, model: Model, name: []const u8, new_url: []const u8, new_hash: ?[]const u8) EditError![]u8 {
    const entry = model.find(name) orelse return error.DependencyNotFound;
    const url = entry.url orelse return error.MissingUrl;
    if (entry.path != null) return error.UnsupportedDependencyShape;
    try requireSafeStringLiteralField(new_url);
    if (new_hash) |hash_value| try requireSafeStringLiteralField(hash_value);
    var updated = try replaceRange(allocator, model.text, url.value_start, url.value_end, new_url);
    errdefer allocator.free(updated);
    if (new_hash) |hash_value| {
        var reparsed = try parse(allocator, updated);
        defer reparsed.deinit(allocator);
        const with_hash = try replaceHash(allocator, reparsed, name, hash_value);
        allocator.free(updated);
        updated = with_hash;
    }
    return updated;
}

/// URI schemes that zigars passes to `zig fetch`, compared case-insensitively
/// as Zig itself does. `git+http` is left out so git fetches use TLS.
/// Local sources are left out: `zig fetch` reads a schemeless path or a
/// `file://` URL from anywhere on the host (Zig ignores the URL host) and
/// extracts it into the workspace, which would bypass the workspace read
/// sandbox. A local package belongs in build.zig.zon as a `.path` dependency.
pub const fetch_url_schemes = [_][]const u8{ "https", "http", "git+https" };

/// Why a URL was refused before it reached `zig fetch`.
pub const FetchUrlRejection = enum {
    /// The URL is empty.
    empty,
    /// The URL starts with `-`, so `zig fetch` would parse it as a flag.
    flag_like,
    /// The URL contains whitespace or a control character.
    control_character,
    /// The URL has no `<scheme>://` prefix.
    missing_scheme,
    /// The URL uses the `file` scheme, which names a host path.
    local_file,
    /// The scheme is not one of `fetch_url_schemes`.
    unsupported_scheme,

    /// Stable snake_case code for structured results.
    pub fn code(self: FetchUrlRejection) []const u8 {
        return @tagName(self);
    }

    /// One-sentence explanation for the structured error `resolution`.
    pub fn message(self: FetchUrlRejection) []const u8 {
        return switch (self) {
            .empty => "The dependency URL is empty.",
            .flag_like => "The URL starts with '-', so zig fetch would parse it as a flag; zigars does not forward zig fetch flags.",
            .control_character => "The URL contains whitespace or a control character.",
            .missing_scheme => "The URL has no scheme; use an https://, http://, or git+https:// URL. A local package belongs in build.zig.zon as a .path dependency.",
            .local_file => "file:// URLs are refused: zig fetch would read a host path outside the workspace sandbox and extract it into the workspace. Declare a local package as a .path dependency instead.",
            .unsupported_scheme => "The URL scheme is not supported; use https://, http://, or git+https://.",
        };
    }
};

/// Length of the base64url digest that ends a Zig package hash
/// (`<name>-<version>-<digest>`), as printed by Zig 0.14 and later.
const package_hash_digest_len = 44;
/// Length of a pre-0.14 multihash (`1220` followed by 64 hex digits).
const multihash_package_hash_len = 68;
/// Upper bound on any accepted package hash token.
const package_hash_max_len = 256;

/// Returns the package hash reported by `zig fetch`, borrowed from `stdout`
/// or `stderr`, or null when neither stream holds one.
///
/// Zig 0.14 and later print only the bare hash on stdout, for example
/// `foo-1.0.0-AmyDTowAAABb720_VYJS_nSk2fHn88pC2O6US1roYeFT`, or
/// `N-V-__8AAAo...` for a package without a name and version. Older releases
/// printed a bare `1220...` multihash. The bare form is taken only from the
/// first non-empty stdout line. The labelled `hash: <value>` and
/// `.hash = "<value>"` forms are still accepted from either stream.
pub fn fetchedHashFromOutput(stdout: []const u8, stderr: []const u8) ?[]const u8 {
    if (bareFetchedHash(stdout)) |hash| return hash;
    return labelledFetchedHash(stdout) orelse labelledFetchedHash(stderr);
}

/// True when `token` has the shape of a Zig package hash: either
/// `<name>-<version>-<44-char base64url digest>` or a pre-0.14 `1220` multihash.
pub fn isPackageHash(token: []const u8) bool {
    if (token.len == 0 or token.len > package_hash_max_len) return false;
    for (token) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.' or byte == '+';
        if (!ok) return false;
    }
    if (token.len == multihash_package_hash_len and std.mem.startsWith(u8, token, "1220")) {
        for (token) |byte| if (!std.ascii.isHex(byte)) return false;
        return true;
    }
    if (token.len <= package_hash_digest_len + 1) return false;
    const separator = token.len - package_hash_digest_len - 1;
    if (token[separator] != '-') return false;
    // The `<name>-<version>` prefix (`N-V` for unnamed packages) needs both parts.
    const prefix = token[0..separator];
    const dash = std.mem.indexOfScalar(u8, prefix, '-') orelse return false;
    if (dash == 0 or dash == prefix.len - 1) return false;
    for (token[separator + 1 ..]) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    }
    return true;
}

/// Returns the first non-empty line of `text` when it is a bare package hash.
fn bareFetchedHash(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        return if (isPackageHash(trimmed)) trimmed else null;
    }
    return null;
}

/// Returns the value of the first `hash: <value>` or `.hash = "<value>"` line.
fn labelledFetchedHash(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "hash:")) {
            const value = std.mem.trim(u8, trimmed["hash:".len..], " \t");
            if (isPackageHash(value)) return value;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, ".hash = \"")) {
            const start = ".hash = \"".len;
            const end = std.mem.indexOfScalarPos(u8, trimmed, start, '"') orelse continue;
            const value = trimmed[start..end];
            if (isPackageHash(value)) return value;
        }
    }
    return null;
}

/// Checks a URL before zigars passes it to `zig fetch` as a positional
/// operand. Returns null when the URL is acceptable.
pub fn checkFetchUrl(url: []const u8) ?FetchUrlRejection {
    if (url.len == 0) return .empty;
    if (url[0] == '-') return .flag_like;
    for (url) |byte| {
        if (byte <= ' ' or byte == 0x7f) return .control_character;
    }
    // A URI scheme ends at the first ':', so `file:/etc/passwd` is a file URL
    // even without `//`; name it as such instead of "missing scheme".
    if (std.mem.indexOfScalar(u8, url, ':')) |colon| {
        if (std.ascii.eqlIgnoreCase(url[0..colon], "file")) return .local_file;
    }
    const separator = std.mem.indexOf(u8, url, "://") orelse return .missing_scheme;
    const scheme = url[0..separator];
    if (scheme.len == 0) return .missing_scheme;
    for (fetch_url_schemes) |allowed| {
        if (std.ascii.eqlIgnoreCase(scheme, allowed)) return null;
    }
    return .unsupported_scheme;
}

const Block = struct {
    open_brace: usize,
    close_brace: usize,
};

const ParsedName = struct {
    value: []const u8,
    end: usize,
};

fn findDependenciesBlock(text: []const u8) ?Block {
    var cursor: usize = 0;
    while (cursor < text.len) {
        const skipped = skipStringOrComment(text, cursor);
        if (skipped != cursor) {
            cursor = skipped;
            continue;
        }
        if (text[cursor] == '.' and std.mem.startsWith(u8, text[cursor..], ".dependencies")) {
            var scan = cursor + ".dependencies".len;
            scan = skipHorizontal(text, scan, text.len);
            if (scan < text.len and text[scan] == '=') {
                scan = skipHorizontal(text, scan + 1, text.len);
                // Require `.{ ` immediately after `=`; bare struct literal `.{` means
                // the dependencies value is an anonymous struct literal as expected.
                if (scan + 1 < text.len and text[scan] == '.' and text[scan + 1] == '{') {
                    const open = scan + 1;
                    if (findMatchingBrace(text, open)) |close| return .{ .open_brace = open, .close_brace = close };
                    return null;
                }
            }
            cursor += ".dependencies".len;
            continue;
        }
        cursor += 1;
    }
    return null;
}

fn parseName(text: []const u8, start: usize) ?ParsedName {
    if (start >= text.len or text[start] != '.') return null;
    // Handle quoted identifier syntax `.@"gamma-dash"` used for names that
    // contain hyphens or other characters not allowed in plain identifiers.
    if (start + 2 < text.len and text[start + 1] == '@' and text[start + 2] == '"') {
        const value_start = start + 3;
        const value_end = scanStringEnd(text, value_start) orelse return null;
        return .{ .value = text[value_start..value_end], .end = value_end + 1 };
    }
    var end = start + 1;
    while (end < text.len) : (end += 1) {
        const c = text[end];
        if (!std.ascii.isAlphanumeric(c) and c != '_') break;
    }
    if (end == start + 1) return null;
    return .{ .value = text[start + 1 .. end], .end = end };
}

fn fieldInEntry(_: []const u8, entry_start: usize, entry_text: []const u8, field_name: []const u8) ?Field {
    const field_idx = findFieldToken(entry_text, field_name) orelse return null;
    var cursor = field_idx + field_name.len;
    cursor = skipHorizontal(entry_text, cursor, entry_text.len);
    if (cursor >= entry_text.len or entry_text[cursor] != '=') return null;
    cursor = skipHorizontal(entry_text, cursor + 1, entry_text.len);
    if (cursor >= entry_text.len or entry_text[cursor] != '"') return null;
    const value_start_local = cursor + 1;
    const value_end_local = scanStringEnd(entry_text, value_start_local) orelse return null;
    return .{
        .value = entry_text[value_start_local..value_end_local],
        .value_start = entry_start + value_start_local,
        .value_end = entry_start + value_end_local,
    };
}

/// Finds the local offset of `field_name` as a real field token directly inside the
/// dependency literal body (brace depth 1), skipping string literals and `//` comments.
///
/// `entry_text` spans `.name = .{ ... }`, so the body fields live at depth 1. This avoids
/// matching the literal `.url`/`.hash`/`.path` inside a comment or another field's value.
fn findFieldToken(entry_text: []const u8, field_name: []const u8) ?usize {
    var cursor: usize = 0;
    var depth: usize = 0;
    while (cursor < entry_text.len) {
        const skipped = skipStringOrComment(entry_text, cursor);
        if (skipped != cursor) {
            cursor = skipped;
            continue;
        }
        const c = entry_text[cursor];
        if (c == '{') {
            depth += 1;
            cursor += 1;
            continue;
        }
        if (c == '}') {
            if (depth > 0) depth -= 1;
            cursor += 1;
            continue;
        }
        if (depth == 1 and c == '.' and matchesFieldToken(entry_text, cursor, field_name)) {
            return cursor;
        }
        cursor += 1;
    }
    return null;
}

/// Reports whether `field_name` appears at `index` as a complete leading-dot token.
fn matchesFieldToken(entry_text: []const u8, index: usize, field_name: []const u8) bool {
    if (index + field_name.len > entry_text.len) return false;
    if (!std.mem.eql(u8, entry_text[index .. index + field_name.len], field_name)) return false;
    const after = index + field_name.len;
    if (after < entry_text.len) {
        const next = entry_text[after];
        if (std.ascii.isAlphanumeric(next) or next == '_') return false;
    }
    return true;
}

fn scanStringEnd(text: []const u8, value_start: usize) ?usize {
    var cursor = value_start;
    var escaping = false;
    while (cursor < text.len) : (cursor += 1) {
        const c = text[cursor];
        if (escaping) {
            escaping = false;
            continue;
        }
        if (c == '\\') {
            escaping = true;
            continue;
        }
        if (c == '"') return cursor;
    }
    return null;
}

fn findMatchingBrace(text: []const u8, open: usize) ?usize {
    if (open >= text.len or text[open] != '{') return null;
    var depth: usize = 0;
    var cursor = open;
    while (cursor < text.len) {
        const skipped = skipStringOrComment(text, cursor);
        if (skipped != cursor) {
            cursor = skipped;
            continue;
        }
        const c = text[cursor];
        if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            depth -= 1;
            if (depth == 0) return cursor;
        }
        cursor += 1;
    }
    return null;
}

fn skipStringOrComment(text: []const u8, cursor: usize) usize {
    if (cursor >= text.len) return cursor;
    const c = text[cursor];
    if (c == '"') {
        var i = cursor + 1;
        var escaping = false;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (escaping) {
                escaping = false;
                continue;
            }
            if (ch == '\\') {
                escaping = true;
                continue;
            }
            if (ch == '"') return i + 1;
        }
        return i;
    }
    if (c == '/' and cursor + 1 < text.len and text[cursor + 1] == '/') {
        var i = cursor + 2;
        while (i < text.len and text[i] != '\n') : (i += 1) {}
        return i;
    }
    return cursor;
}

fn skipHorizontal(text: []const u8, start: usize, end: usize) usize {
    var cursor = start;
    while (cursor < end and (text[cursor] == ' ' or text[cursor] == '\t')) : (cursor += 1) {}
    return cursor;
}

fn skipSpaceAndComments(text: []const u8, start: usize, end: usize) usize {
    var cursor = start;
    while (cursor < end) {
        while (cursor < end and std.ascii.isWhitespace(text[cursor])) : (cursor += 1) {}
        if (cursor + 1 < end and text[cursor] == '/' and text[cursor + 1] == '/') {
            cursor += 2;
            while (cursor < end and text[cursor] != '\n') : (cursor += 1) {}
            continue;
        }
        break;
    }
    return cursor;
}

// Rejects names that do not match `[A-Za-z_][A-Za-z0-9_]*` to prevent the
// generated `.name = .{ ... }` literal from being syntactically malformed.
fn requireSafeDependencyName(name: []const u8) EditError!void {
    if (name.len == 0) return error.InvalidDependencyField;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return error.InvalidDependencyField;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidDependencyField;
    }
}

// Rejects control characters, DEL, double-quote, and backslash to prevent
// quote-close or escape injection into a generated string literal field.
fn requireSafeStringLiteralField(value: []const u8) EditError!void {
    for (value) |c| {
        if (c < 0x20 or c == 0x7f or c == '"' or c == '\\') return error.InvalidDependencyField;
    }
}

fn lineNumber(text: []const u8, offset: usize) usize {
    var line: usize = 1;
    for (text[0..@min(offset, text.len)]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

fn lineStart(text: []const u8, offset: usize) usize {
    var cursor = @min(offset, text.len);
    while (cursor > 0 and text[cursor - 1] != '\n') : (cursor -= 1) {}
    return cursor;
}

// Infers the indentation to use when inserting a new field into an existing
// entry. Prefers the leading whitespace from the URL field line when present;
// falls back to the entry's own indentation plus four spaces.
fn detectFieldIndent(allocator: std.mem.Allocator, text: []const u8, entry: Dependency) ![]u8 {
    if (entry.url) |field| {
        const start = lineStart(text, field.value_start);
        var end = start;
        while (end < text.len and (text[end] == ' ' or text[end] == '\t')) : (end += 1) {}
        if (end > start) return allocator.dupe(u8, text[start..end]);
    }
    const entry_line = lineStart(text, entry.entry_start);
    var end = entry_line;
    while (end < text.len and (text[end] == ' ' or text[end] == '\t')) : (end += 1) {}
    return std.fmt.allocPrint(allocator, "{s}    ", .{text[entry_line..end]});
}

// Infers the indentation for a new entry by reading the closing-brace line's
// leading whitespace and adding four spaces to match the block's inner indent.
fn detectBlockIndent(allocator: std.mem.Allocator, text: []const u8, close_brace: usize) ![]u8 {
    const block_line = lineStart(text, close_brace);
    var end = block_line;
    while (end < text.len and (text[end] == ' ' or text[end] == '\t')) : (end += 1) {}
    return std.fmt.allocPrint(allocator, "{s}    ", .{text[block_line..end]});
}

fn replaceRange(allocator: std.mem.Allocator, text: []const u8, start: usize, end: usize, replacement: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(allocator, text.len - (end - start) + replacement.len);
    try out.appendSlice(allocator, text[0..start]);
    try out.appendSlice(allocator, replacement);
    try out.appendSlice(allocator, text[end..]);
    return out.toOwnedSlice(allocator);
}

fn insertRange(allocator: std.mem.Allocator, text: []const u8, at: usize, fragment: []const u8) ![]u8 {
    return replaceRange(allocator, text, at, at, fragment);
}

fn appendDiagnostic(allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic), code: []const u8, message: []const u8, line: usize) !void {
    // Build the owned fields before appending: if the list-grow fails, a bare
    // `diagnostics.append(allocator, .{ .code = try dupe(...), ... })` orphans
    // the already-duped strings. Bind each with an errdefer instead.
    const owned_code = try allocator.dupe(u8, code);
    errdefer allocator.free(owned_code);
    const owned_message = try allocator.dupe(u8, message);
    errdefer allocator.free(owned_message);
    try diagnostics.append(allocator, .{
        .code = owned_code,
        .message = owned_message,
        .line = line,
    });
}
