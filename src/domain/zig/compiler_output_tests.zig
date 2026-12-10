//! Unit tests for compiler_output.zig: located diagnostic parsing, global
//! diagnostic fallback, non-diagnostic line rejection, and triage classification.
const std = @import("std");

const compiler_output = @import("compiler_output.zig");

test "parseCompilerLine extracts located Zig diagnostics" {
    const parsed = compiler_output.parseCompilerLine("src/main.zig:7:11: error: expected type 'u8', found 'u16'").?;

    try std.testing.expectEqualStrings("error", parsed.severity);
    try std.testing.expectEqualStrings("src/main.zig", parsed.path.?);
    try std.testing.expectEqual(@as(i64, 7), parsed.line.?);
    try std.testing.expectEqual(@as(i64, 11), parsed.column.?);
    try std.testing.expectEqualStrings("expected type 'u8', found 'u16'", parsed.message);
    try std.testing.expectEqualStrings("type_mismatch", compiler_output.classifyDiagnosticMessage(parsed.message));
}

test "parseCompilerLine handles global diagnostics and ignores ordinary lines" {
    const global = compiler_output.parseCompilerLine("error: unable to load 'missing.zig'").?;

    try std.testing.expectEqualStrings("error", global.severity);
    try std.testing.expect(global.path == null);
    try std.testing.expectEqualStrings("missing_file_or_import", compiler_output.classifyDiagnosticMessage(global.message));
    try std.testing.expect(compiler_output.parseCompilerLine("Build Summary: 1/1 steps succeeded") == null);
}

// Real `zig build` output from Zig 0.17.1 for one type error on a line whose
// source text contains `: error: `.
const one_error_build_output =
    \\install
    \\+- install demo
    \\   +- compile exe demo debug native 1 errors
    \\src/e1.zig:3:19: error: expected type 'u8', found '*const [18:0]u8'
    \\    const x: u8 = "status: error: bad";
    \\                  ^~~~~~~~~~~~~~~~~~~~
    \\referenced by:
    \\    callMain [inlined]: /opt/zig/lib/std/start.zig:788:64
    \\    2 reference(s) hidden; use '-freference-trace=5' to see all references
    \\error: 1 compilation errors
    \\failed command: /opt/zig/zig build-exe -Mroot=src/e1.zig --listen=-
    \\
    \\Build Summary: 0/3 steps succeeded (1 failed)
    \\install transitive failure
    \\+- install demo transitive failure
    \\   +- compile exe demo debug native 1 errors
;

test "parseCompilerLine reports one compile error once" {
    var errors: usize = 0;
    var total: usize = 0;
    var lines = std.mem.splitScalar(u8, one_error_build_output, '\n');
    while (lines.next()) |line| {
        const parsed = compiler_output.parseCompilerLine(line) orelse continue;
        total += 1;
        if (std.mem.eql(u8, parsed.severity, "error")) errors += 1;
        try std.testing.expectEqualStrings("src/e1.zig", parsed.path.?);
    }
    try std.testing.expectEqual(@as(usize, 1), errors);
    try std.testing.expectEqual(@as(usize, 1), total);
}

test "parseCompilerLine rejects source echoes and unlocated severity markers" {
    // Echo of a top-level declaration: column 0, but no location before the marker.
    try std.testing.expect(compiler_output.parseCompilerLine("const x: u8 = \"a: error: b\";") == null);
    try std.testing.expect(compiler_output.parseCompilerLine("    const x: u8 = \"status: error: bad\";") == null);
    try std.testing.expect(compiler_output.parseCompilerLine("    src/a.zig:1:2: error: indented") == null);
    try std.testing.expect(compiler_output.parseCompilerLine("    note: indented linker note") == null);
    try std.testing.expect(compiler_output.parseCompilerLine("src/a.zig:x:2: error: not a line number") == null);
    try std.testing.expect(compiler_output.parseCompilerLine("src/a.zig:+1:2: error: signed") == null);
    try std.testing.expect(compiler_output.parseCompilerLine(":1:2: error: no path") == null);

    // The first severity marker decides; a later one is message text.
    const note = compiler_output.parseCompilerLine("src/a.zig:4:5: note: see: error: here").?;
    try std.testing.expectEqualStrings("note", note.severity);
    try std.testing.expectEqualStrings("see: error: here", note.message);
    try std.testing.expect(compiler_output.parseLocatedCompilerLine("src/a.zig:4:5: note: see: error: here", "error") == null);

    const windows = compiler_output.parseCompilerLine("C:\\src\\a.zig:3:5: warning: msg").?;
    try std.testing.expectEqualStrings("C:\\src\\a.zig", windows.path.?);
    try std.testing.expectEqual(@as(i64, 3), windows.line.?);
}

test "isSummaryLine recognises the compiler's closing lines only" {
    try std.testing.expect(compiler_output.isSummaryLine("error: 1 compilation errors"));
    try std.testing.expect(compiler_output.isSummaryLine("error: 12 compilation errors"));
    try std.testing.expect(compiler_output.isSummaryLine("error: the following command failed with 4 compilation errors:"));
    try std.testing.expect(compiler_output.isSummaryLine("error: the following build command failed with exit code 1:"));
    try std.testing.expect(compiler_output.isSummaryLine("error: the following test command terminated with signal ABRT:"));
    try std.testing.expect(!compiler_output.isSummaryLine("error: unable to load 'missing.zig'"));
    try std.testing.expect(!compiler_output.isSummaryLine("error: 3 is not a count"));
    try std.testing.expect(!compiler_output.isSummaryLine("src/a.zig:1:1: error: 1 compilation errors"));
    try std.testing.expect(compiler_output.parseCompilerLine("error: 1 compilation errors") == null);
    try std.testing.expect(compiler_output.parseCompilerLine("error: the following command failed with 1 compilation errors:") == null);
}

test "astCheckReproduces accepts parser and AstGen messages only" {
    try std.testing.expect(compiler_output.astCheckReproduces("use of undeclared identifier 'foo'"));
    try std.testing.expect(compiler_output.astCheckReproduces("unused local constant"));
    try std.testing.expect(compiler_output.astCheckReproduces("expected ';' after statement"));
    try std.testing.expect(compiler_output.astCheckReproduces("expected expression, found '}'"));
    try std.testing.expect(!compiler_output.astCheckReproduces("expected type 'u8', found 'u16'"));
    try std.testing.expect(!compiler_output.astCheckReproduces("too big: u64"));
    try std.testing.expect(!compiler_output.astCheckReproduces("expected 2 argument(s), found 1"));
}
