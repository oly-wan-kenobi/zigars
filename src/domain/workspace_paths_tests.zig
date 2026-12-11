//! Tests for workspace_paths.zig: Windows device names and alternate data
//! streams, case-sensitive versus case-insensitive root containment, the
//! path length cap, and the NUL-byte ban.
const std = @import("std");

const workspace_paths = @import("workspace_paths.zig");

test "Windows device names match with or without an extension and in any case" {
    const devices = [_][]const u8{
        "CON",    "con",     "Nul",       "nul.txt",       "AUX.tar.gz", "PRN",
        "COM1",   "com9.md", "LPT1",      "lpt9",          "CON ",       "NUL. ",
        "CONIN$", "conout$", "COM\u{b9}", "LPT\u{b3}.log",
    };
    for (devices) |name| {
        if (!workspace_paths.isWindowsDeviceName(name)) {
            std.debug.print("expected device name: {s}\n", .{name});
            return error.TestExpectedEqual;
        }
    }
    const plain = [_][]const u8{ "CONSOLE", "console.zig", "COM10", "COM0", "LPT", "nullable.zig", "aux_tools", "main.zig", "" };
    for (plain) |name| {
        if (workspace_paths.isWindowsDeviceName(name)) {
            std.debug.print("expected plain name: {s}\n", .{name});
            return error.TestExpectedEqual;
        }
    }
}

test "checkWindowsRelative rejects alternate data streams and device components" {
    const Problem = workspace_paths.WindowsPathProblem;
    try std.testing.expectEqual(@as(?Problem, null), workspace_paths.checkWindowsRelative("src/main.zig"));
    try std.testing.expectEqual(@as(?Problem, null), workspace_paths.checkWindowsRelative("src\\console\\main.zig"));
    try std.testing.expectEqual(@as(?Problem, .alternate_data_stream), workspace_paths.checkWindowsRelative("src/main.zig:hidden"));
    try std.testing.expectEqual(@as(?Problem, .alternate_data_stream), workspace_paths.checkWindowsRelative("src/main.zig::$DATA"));
    try std.testing.expectEqual(@as(?Problem, .alternate_data_stream), workspace_paths.checkWindowsRelative("D:escape.txt"));
    try std.testing.expectEqual(@as(?Problem, .reserved_device_name), workspace_paths.checkWindowsRelative("NUL"));
    try std.testing.expectEqual(@as(?Problem, .reserved_device_name), workspace_paths.checkWindowsRelative("src/con.zig"));
    try std.testing.expectEqual(@as(?Problem, .reserved_device_name), workspace_paths.checkWindowsRelative("logs\\COM1\\out.txt"));
    try std.testing.expectEqualStrings("reserved_device_name", Problem.reserved_device_name.code());
}

test "checkWindowsRelative rejects a component that ends in a dot or a space" {
    // Win32 strips these, so `src\new.zig.` would create `src\new.zig`.
    const Problem = workspace_paths.WindowsPathProblem;
    for ([_][]const u8{ "src/new.zig.", "src\\new.zig ", "src\\new.zig. .", "dir./main.zig", "dir \\main.zig", "notes." }) |path| {
        try std.testing.expectEqual(@as(?Problem, .trailing_dot_or_space), workspace_paths.checkWindowsRelative(path));
    }
    for ([_][]const u8{ "src/new.zig", ".zigars-cache/a.svg", ".gitignore", "a b/c d.txt", "src/./main.zig" }) |path| {
        try std.testing.expectEqual(@as(?Problem, null), workspace_paths.checkWindowsRelative(path));
    }
    try std.testing.expectEqualStrings("trailing_dot_or_space", Problem.trailing_dot_or_space.code());
}

test "isInside compares exactly or case-insensitively at a separator boundary" {
    try std.testing.expect(workspace_paths.isInside("/ws", "/ws", '/', false));
    try std.testing.expect(workspace_paths.isInside("/ws", "/ws/src/main.zig", '/', false));
    try std.testing.expect(!workspace_paths.isInside("/ws", "/wsx/src", '/', false));
    try std.testing.expect(!workspace_paths.isInside("/ws", "/WS/src", '/', false));
    try std.testing.expect(!workspace_paths.isInside("/ws/src", "/ws", '/', false));

    try std.testing.expect(workspace_paths.isInside("C:\\Work\\Proj", "c:\\work\\proj\\src\\main.zig", '\\', true));
    try std.testing.expect(workspace_paths.isInside("C:\\Work\\Proj", "C:\\WORK\\PROJ", '\\', true));
    try std.testing.expect(!workspace_paths.isInside("C:\\Work\\Proj", "C:\\Work\\ProjX\\main.zig", '\\', true));
    try std.testing.expect(!workspace_paths.isInside("C:\\Work\\Proj", "C:\\Work\\Other", '\\', true));
}

test "withinLengthLimit accepts paths below the cap and rejects longer ones" {
    try std.testing.expect(workspace_paths.withinLengthLimit(""));
    try std.testing.expect(workspace_paths.withinLengthLimit("src/main.zig"));
    const at_cap: [workspace_paths.max_path_bytes]u8 = @splat('a');
    try std.testing.expect(workspace_paths.withinLengthLimit(at_cap[1..]));
    try std.testing.expect(!workspace_paths.withinLengthLimit(&at_cap));
    // The size of the input that used to overflow the resolver's stack:
    // 50,000 two-byte components and a file name.
    const deep: [50_000 * 2 + "x.zig".len]u8 = @splat('a');
    try std.testing.expect(!workspace_paths.withinLengthLimit(&deep));
}

test "containsNul finds a NUL byte anywhere in a path" {
    try std.testing.expect(!workspace_paths.containsNul(""));
    try std.testing.expect(!workspace_paths.containsNul("src/main.zig"));
    try std.testing.expect(workspace_paths.containsNul("src/main.zig\x00.svg"));
    try std.testing.expect(workspace_paths.containsNul("\x00"));
    try std.testing.expect(workspace_paths.containsNul("out/report.svg\x00"));
}
