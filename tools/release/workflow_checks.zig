//! Release gate: GitHub Actions supply-chain pinning.
//! Every `uses:` reference in `.github/workflows/*.yml` must name a full
//! 40-character commit SHA (a tag or branch can be moved after review), a
//! local `./` action, or a `docker://` image pinned by `@sha256:` digest. The
//! orchestrator in release_checks.zig runs it as part of artifact-hygiene;
//! per-workflow permission requirements live in release_rules.zig.
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Directory whose workflow files are checked.
pub const workflows_dir = ".github/workflows";

/// Returns the action reference of a YAML `uses:` line, without quotes or a
/// trailing comment, or null when the line is not a `uses:` entry.
pub fn usesReference(line: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, rest, "- ")) rest = std.mem.trimStart(u8, rest[2..], " \t");
    const key = "uses:";
    if (!std.mem.startsWith(u8, rest, key)) return null;
    var value = std.mem.trim(u8, rest[key.len..], " \t\r");
    if (std.mem.indexOf(u8, value, " #")) |comment| value = std.mem.trimEnd(u8, value[0..comment], " \t");
    if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) {
        value = value[1 .. value.len - 1];
    }
    return value;
}

/// Reports whether an action reference is immutable: a local action, a
/// digest-pinned container image, or `owner/repo[/path]@<40 hex SHA>`.
pub fn isPinnedReference(reference: []const u8) bool {
    if (std.mem.startsWith(u8, reference, "./")) return true;
    if (std.mem.startsWith(u8, reference, "docker://")) {
        const digest = std.mem.indexOf(u8, reference, "@sha256:") orelse return false;
        return isLowerHex(reference[digest + "@sha256:".len ..], 64);
    }
    const at = std.mem.lastIndexOfScalar(u8, reference, '@') orelse return false;
    if (at == 0 or std.mem.indexOfScalar(u8, reference[0..at], '/') == null) return false;
    return isLowerHex(reference[at + 1 ..], 40);
}

/// True when `text` is exactly `len` lowercase hexadecimal characters.
fn isLowerHex(text: []const u8, len: usize) bool {
    if (text.len != len) return false;
    for (text) |c| {
        if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

/// Checks every workflow file and reports each unpinned `uses:` reference.
pub fn checkWorkflowActionPins(allocator: Allocator, io: Io) !bool {
    var dir = Io.Dir.cwd().openDir(io, workflows_dir, .{ .iterate = true }) catch |err| {
        try stderrPrint(io, "workflow pin check could not open {s}: {s}\n", .{ workflows_dir, @errorName(err) });
        return false;
    };
    defer dir.close(io);

    var ok = true;
    var checked: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".yml") and !std.mem.endsWith(u8, entry.name, ".yaml")) continue;
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ workflows_dir, entry.name });
        defer allocator.free(path);
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| {
            try stderrPrint(io, "workflow pin check could not read {s}: {s}\n", .{ path, @errorName(err) });
            ok = false;
            continue;
        };
        defer allocator.free(bytes);
        checked += 1;
        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            line_no += 1;
            const reference = usesReference(line) orelse continue;
            if (isPinnedReference(reference)) continue;
            try stderrPrint(io, "workflow pin check: {s}:{d} uses `{s}`; pin a full 40-character commit SHA with a trailing `# vX.Y.Z` comment\n", .{ path, line_no, reference });
            ok = false;
        }
    }
    if (checked == 0) {
        try stderrPrint(io, "workflow pin check found no workflow files under {s}\n", .{workflows_dir});
        ok = false;
    }
    return ok;
}

/// Writes one formatted diagnostic line to stderr.
fn stderrPrint(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [1024]u8 = undefined;
    var writer = Io.File.stderr().writer(io, &buffer);
    try writer.interface.print(fmt, args);
    try writer.interface.flush();
}

test "usesReference extracts the reference from step and list forms" {
    try std.testing.expectEqualStrings("actions/checkout@abc", usesReference("      uses: actions/checkout@abc").?);
    try std.testing.expectEqualStrings("actions/checkout@abc", usesReference("      - uses: actions/checkout@abc  # v4").?);
    try std.testing.expectEqualStrings("./local", usesReference("    uses: \"./local\"").?);
    try std.testing.expectEqualStrings("o/r@x", usesReference("uses: 'o/r@x'\r").?);
    try std.testing.expect(usesReference("      # uses: actions/checkout@v4") == null);
    try std.testing.expect(usesReference("      run: echo uses: nothing") == null);
    try std.testing.expect(usesReference("      name: Checkout") == null);
}

test "isPinnedReference accepts only immutable references" {
    try std.testing.expect(isPinnedReference("actions/checkout@34e114876b0b11c390a56381ad16ebd13914f8d5"));
    try std.testing.expect(isPinnedReference("github/codeql-action/init@915412ff23e8b7659517e607487dbeae018f2934"));
    try std.testing.expect(isPinnedReference("./.github/actions/setup"));
    try std.testing.expect(isPinnedReference("docker://alpine@sha256:" ++ "0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef" ++ "0123456789abcdef"));

    try std.testing.expect(!isPinnedReference("actions/checkout@v4"));
    try std.testing.expect(!isPinnedReference("actions/checkout@main"));
    try std.testing.expect(!isPinnedReference("actions/checkout@34e1148"));
    try std.testing.expect(!isPinnedReference("actions/checkout@34E114876B0B11C390A56381AD16EBD13914F8D5"));
    try std.testing.expect(!isPinnedReference("actions/checkout"));
    try std.testing.expect(!isPinnedReference("@34e114876b0b11c390a56381ad16ebd13914f8d5"));
    try std.testing.expect(!isPinnedReference("docker://alpine:3.20"));
}

test "checkWorkflowActionPins passes on the repository workflows" {
    try std.testing.expect(try checkWorkflowActionPins(std.testing.allocator, std.testing.io));
}
