//! Parser/toolchain version awareness for parser-backed evidence.
//!
//! zigars parses Zig source with the `std.zig.Ast` compiled into its own
//! binary, while the project builds with whatever `zig` the operator
//! configured. Zig syntax changes between minor releases (0.17 removed the
//! `**` array repetition operator, for example), so a parse verdict from one
//! release says little about another. This module compares the two versions,
//! decides when parser-backed results need a caveat and a lower confidence
//! tier, and classifies a syntax cross-check against the project toolchain.
//! Pure: no IO, no allocation except where a caller-owned message is built.
//! The parser release itself is a build fact supplied by the caller (infra
//! reports it with the project version; see ports.ToolchainVersionResult).
const std = @import("std");

/// Project Zig minor releases zigars supports, as major.minor pairs.
pub const supported_minors = [_][2]u64{ .{ 0, 16 }, .{ 0, 17 } };

/// Supported project Zig releases rendered for clients.
pub const supported_window = [_][]const u8{ "0.16.x", "0.17.x" };

/// One-line description of the supported window for prose and resolutions.
pub const supported_window_text = "projects on Zig 0.16.x and 0.17.x";

/// The cross-check command zigars runs with the project toolchain.
pub const crosscheck_tool = "zig ast-check";

/// A supported Zig minor release. Version-keyed data bundled with zigars
/// (builtin catalog, langref fallback, migration tables) is keyed by these,
/// one entry per `supported_minors` pair.
pub const Release = enum {
    @"0.16",
    @"0.17",

    /// Serialized release token (`0.16`, `0.17`).
    pub fn text(self: Release) []const u8 {
        return @tagName(self);
    }
};

/// The newest bundled release; used when the project version is unknown.
pub const newest_release: Release = .@"0.17";

/// Every bundled release, oldest first.
pub const bundled_releases = [_]Release{ .@"0.16", .@"0.17" };

/// How a bundled release relates to the project's Zig version.
pub const ReleaseMatch = enum {
    /// The project release is a bundled release.
    exact,
    /// The project predates every bundled release; the oldest is used.
    project_older_than_bundled,
    /// The project is newer than every bundled release; the newest is used.
    project_newer_than_bundled,
    /// The project version is unknown or unparsable; the newest is used.
    project_version_unknown,

    /// Serialized match token.
    pub fn text(self: ReleaseMatch) []const u8 {
        return @tagName(self);
    }
};

/// A bundled release chosen for a project version.
pub const ReleaseSelection = struct {
    release: Release,
    match: ReleaseMatch,
};

/// Picks the bundled release for a project Zig version by major.minor: an
/// exact release when bundled, otherwise the closest bundled release, and the
/// newest one when the version is unknown.
pub fn selectRelease(project_version: ?[]const u8) ReleaseSelection {
    const unknown: ReleaseSelection = .{ .release = newest_release, .match = .project_version_unknown };
    const minor = parseMajorMinor(project_version orelse return unknown) orelse return unknown;
    for (bundled_releases) |release| {
        const bundled = parseMajorMinor(release.text()).?;
        if (bundled[0] == minor[0] and bundled[1] == minor[1]) return .{ .release = release, .match = .exact };
    }
    const oldest = parseMajorMinor(bundled_releases[0].text()).?;
    if (minor[0] < oldest[0] or (minor[0] == oldest[0] and minor[1] < oldest[1])) {
        return .{ .release = bundled_releases[0], .match = .project_older_than_bundled };
    }
    return .{ .release = newest_release, .match = .project_newer_than_bundled };
}

/// The bundled releases one piece of version-keyed data applies to.
pub const ReleaseSpan = enum {
    /// Every bundled release.
    all,
    /// Zig 0.16 only (removed or replaced in 0.17).
    only_0_16,
    /// Zig 0.17 and later.
    since_0_17,

    /// True when the data applies to `release`.
    pub fn includes(self: ReleaseSpan, release: Release) bool {
        return switch (self) {
            .all => true,
            .only_0_16 => release == .@"0.16",
            .since_0_17 => release == .@"0.17",
        };
    }
};

/// Where the effective project Zig version came from.
pub const VersionSource = enum {
    /// `zig version` of the configured Zig.
    zig_version,
    /// build.zig.zon `minimum_zig_version` (the configured Zig did not answer).
    build_zon_minimum,
    /// Neither source was available.
    none,
};

/// Inputs for one assessment; slices are borrowed.
pub const Input = struct {
    /// Zig release of the in-process `std.zig.Ast` parser.
    parser_version: []const u8 = "unknown",
    /// Trimmed `zig version` output of the configured Zig, when known.
    project_version: ?[]const u8 = null,
    /// build.zig.zon `minimum_zig_version`, when declared.
    minimum_zig_version: ?[]const u8 = null,
};

/// Parser/project version comparison; slices borrow from the Input.
pub const Assessment = struct {
    parser_version: []const u8,
    /// Effective project version: `zig version` when known, else the declared minimum.
    project_version: ?[]const u8,
    source: VersionSource,
    minimum_zig_version: ?[]const u8,
    /// True when parser and project share a major.minor release; null when unknown.
    match: ?bool,
    /// Whether the effective project version is inside `supported_window`; null when unknown.
    in_supported_window: ?bool,

    /// True only when both versions are known and their major.minor differ.
    pub fn mismatch(self: Assessment) bool {
        return self.match == false;
    }
};

/// Compares the parser release with the project release by major.minor.
/// Patch releases do not change syntax, so 0.17.0 and 0.17.1 match.
pub fn assess(input: Input) Assessment {
    const minimum = nonEmpty(input.minimum_zig_version);
    const active = nonEmpty(input.project_version);
    const effective: ?[]const u8 = active orelse minimum;
    const source: VersionSource = if (active != null) .zig_version else if (minimum != null) .build_zon_minimum else .none;
    const parser_minor = parseMajorMinor(input.parser_version);
    const project_minor = if (effective) |version| parseMajorMinor(version) else null;
    const match: ?bool = if (parser_minor != null and project_minor != null)
        parser_minor.?[0] == project_minor.?[0] and parser_minor.?[1] == project_minor.?[1]
    else
        null;
    return .{
        .parser_version = input.parser_version,
        .project_version = effective,
        .source = source,
        .minimum_zig_version = minimum,
        .match = match,
        .in_supported_window = if (project_minor) |minor| inSupportedWindow(minor) else null,
    };
}

/// Returns whether a major.minor pair is one of `supported_minors`.
pub fn inSupportedWindow(minor: [2]u64) bool {
    for (supported_minors) |supported| {
        if (supported[0] == minor[0] and supported[1] == minor[1]) return true;
    }
    return false;
}

/// Parses the leading `major.minor` of a Zig version string such as
/// `0.17.1`, `0.16.0-dev.1234+abcdef`, or `v0.16`. Returns null when the
/// string does not start with two dot-separated numbers.
pub fn parseMajorMinor(raw: []const u8) ?[2]u64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\"'");
    var rest = if (trimmed.len > 0 and trimmed[0] == 'v') trimmed[1..] else trimmed;
    var parts: [2]u64 = undefined;
    for (&parts, 0..) |*part, index| {
        var digits: usize = 0;
        while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
        if (digits == 0) return null;
        part.* = std.fmt.parseInt(u64, rest[0..digits], 10) catch return null;
        rest = rest[digits..];
        if (index == 0) {
            if (rest.len == 0 or rest[0] != '.') return null;
            rest = rest[1..];
        }
    }
    return parts;
}

/// Lowers a serialized confidence tier by one step: high to medium, medium to
/// low. Low and unknown tiers are returned unchanged.
pub fn downgradeConfidence(confidence: []const u8) []const u8 {
    if (std.mem.eql(u8, confidence, "high")) return "medium";
    if (std.mem.eql(u8, confidence, "medium")) return "low";
    return confidence;
}

/// Serialized name of a version source.
pub fn sourceName(source: VersionSource) []const u8 {
    return @tagName(source);
}

/// Human-readable origin of the project version for messages.
pub fn sourceLabel(source: VersionSource) []const u8 {
    return switch (source) {
        .zig_version => "`zig version`",
        .build_zon_minimum => "build.zig.zon minimum_zig_version",
        .none => "unknown",
    };
}

/// Builds the caller-owned limitation attached to mismatched parser results.
pub fn mismatchLimitation(allocator: std.mem.Allocator, assessment: Assessment) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "Toolchain mismatch: zigars parsed this source with the Zig {s} std.zig.Ast parser, but the project toolchain is Zig {s} (from {s}). Syntax that changed between these releases can be accepted or rejected differently, so confidence is one tier lower; see syntax_crosscheck for the project toolchain's own verdict.",
        .{ assessment.parser_version, assessment.project_version orelse "unknown", sourceLabel(assessment.source) },
    );
}

/// How the in-process parser and the project toolchain judged one file.
pub const Agreement = enum {
    /// Both accepted the file.
    both_accept,
    /// Both rejected the file.
    both_reject,
    /// The in-process parser reported syntax errors; the project toolchain accepted the file.
    parser_rejects_toolchain_accepts,
    /// The in-process parser accepted the file; the project toolchain rejected it.
    parser_accepts_toolchain_rejects,
    /// The project toolchain verdict is unknown (it could not run or timed out).
    unavailable,
};

/// Classifies one file from the parser verdict and the toolchain verdict.
pub fn classify(parser_ok: bool, toolchain_ok: ?bool) Agreement {
    const accepted = toolchain_ok orelse return .unavailable;
    if (parser_ok and accepted) return .both_accept;
    if (!parser_ok and !accepted) return .both_reject;
    return if (accepted) .parser_rejects_toolchain_accepts else .parser_accepts_toolchain_rejects;
}

/// True when the two verdicts disagree.
pub fn isDisagreement(agreement: Agreement) bool {
    return agreement == .parser_rejects_toolchain_accepts or agreement == .parser_accepts_toolchain_rejects;
}

/// Serialized name of an agreement.
pub fn agreementName(agreement: Agreement) []const u8 {
    return @tagName(agreement);
}

/// Labels for `agreementNote`; slices are borrowed.
pub const NoteInput = struct {
    file: []const u8,
    agreement: Agreement,
    parser_version: []const u8,
    project_version: ?[]const u8,
    unavailable_reason: ?[]const u8 = null,
};

/// Builds a caller-owned sentence that states the parser and toolchain verdicts
/// explicitly, including which one to trust when they disagree.
pub fn agreementNote(allocator: std.mem.Allocator, input: NoteInput) ![]u8 {
    const project = input.project_version orelse "unknown";
    return switch (input.agreement) {
        .both_accept => std.fmt.allocPrint(allocator, "The project toolchain (Zig {s}) also accepts {s} with `zig ast-check`.", .{ project, input.file }),
        .both_reject => std.fmt.allocPrint(allocator, "The project toolchain (Zig {s}) also rejects {s} with `zig ast-check`; see stderr_excerpt for its diagnostics.", .{ project, input.file }),
        .parser_rejects_toolchain_accepts => std.fmt.allocPrint(
            allocator,
            "The in-process Zig {s} parser reported syntax errors in {s}, but the project toolchain (Zig {s}) accepts the file with `zig ast-check`: the parse errors come from the parser release, not from the project source.",
            .{ input.parser_version, input.file, project },
        ),
        .parser_accepts_toolchain_rejects => std.fmt.allocPrint(
            allocator,
            "The in-process Zig {s} parser accepted {s}, but the project toolchain (Zig {s}) rejects it with `zig ast-check`: trust the toolchain diagnostics in stderr_excerpt over this parser-backed result.",
            .{ input.parser_version, input.file, project },
        ),
        .unavailable => std.fmt.allocPrint(allocator, "The project toolchain cross-check for {s} could not run ({s}).", .{ input.file, input.unavailable_reason orelse "unknown reason" }),
    };
}

/// `zig build -Doptimize=` values for `std.Build.standardOptimizeOption`.
pub const OptimizeMode = enum { debug, safe, fast, small };

/// Spells an optimize mode for the project's Zig release. Zig 0.17 renamed
/// the values to debug, safe, fast, and small and still accepts the 0.16
/// spellings (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall), while Zig 0.16
/// rejects the new ones; an unknown or pre-0.17 project gets the 0.16
/// spelling, which both supported releases accept.
pub fn optimizeModeName(mode: OptimizeMode, project_version: ?[]const u8) []const u8 {
    if (usesRenamedOptimizeModes(project_version)) return @tagName(mode);
    return switch (mode) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}

/// All optimize values joined with `|`, spelled for the project's Zig release.
pub fn optimizeModeChoices(project_version: ?[]const u8) []const u8 {
    return if (usesRenamedOptimizeModes(project_version)) "debug|safe|fast|small" else "Debug|ReleaseSafe|ReleaseFast|ReleaseSmall";
}

/// True when the project's Zig release is 0.17 or newer.
fn usesRenamedOptimizeModes(project_version: ?[]const u8) bool {
    const minor = parseMajorMinor(project_version orelse return false) orelse return false;
    return minor[0] > 0 or minor[1] >= 17;
}

/// Returns a bounded excerpt of command stderr: at most `max_lines` lines and
/// `max_bytes` bytes, trimmed. Borrows from `stderr`.
pub fn stderrExcerpt(stderr: []const u8, max_lines: usize, max_bytes: usize) []const u8 {
    const trimmed = std.mem.trim(u8, stderr, " \t\r\n");
    var end: usize = 0;
    var lines: usize = 0;
    while (end < trimmed.len and end < max_bytes) : (end += 1) {
        if (trimmed[end] == '\n') {
            lines += 1;
            if (lines >= max_lines) break;
        }
    }
    return std.mem.trimEnd(u8, trimmed[0..end], " \t\r\n");
}

/// Treats empty or whitespace-only strings as absent.
fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    const trimmed = std.mem.trim(u8, text, " \t\r\n\"'");
    return if (trimmed.len == 0) null else trimmed;
}
