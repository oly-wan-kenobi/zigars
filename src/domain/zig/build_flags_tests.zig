//! Tests for build_flags.zig: every denied flag spelling in both modes, the
//! `--` boundary for `zig build`, path-operand confinement for compiler
//! commands, and the benign arguments that must keep passing through.
const std = @import("std");

const build_flags = @import("build_flags.zig");

/// Asserts that `args` is rejected in `mode` on `offending` with `reason`.
fn expectRejected(mode: build_flags.Mode, args: []const []const u8, offending: []const u8, reason: build_flags.Reason) !void {
    const rejection = build_flags.check(mode, args) orelse {
        std.debug.print("expected rejection for {s} in {s} mode\n", .{ offending, mode.text() });
        return error.TestExpectedRejection;
    };
    try std.testing.expectEqualStrings(offending, rejection.arg);
    try std.testing.expectEqual(reason, rejection.reason);
    try std.testing.expectEqual(mode, rejection.mode);
}

test "build mode rejects every workspace-escaping zig build flag in each operand form" {
    const cases = [_]struct { args: []const []const u8, reason: build_flags.Reason }{
        .{ .args = &.{ "--prefix", "/tmp/escape" }, .reason = .install_output },
        .{ .args = &.{"--prefix=/tmp/escape"}, .reason = .install_output },
        .{ .args = &.{ "-p", "/tmp/escape" }, .reason = .install_output },
        .{ .args = &.{ "--prefix-lib-dir", "/tmp/escape" }, .reason = .install_output },
        .{ .args = &.{"--prefix-exe-dir=/tmp/escape"}, .reason = .install_output },
        .{ .args = &.{ "--prefix-include-dir", "/tmp/escape" }, .reason = .install_output },
        .{ .args = &.{"-femit-bin=/tmp/escape/out"}, .reason = .emit_output },
        .{ .args = &.{"--verbose-llvm-ir=/tmp/escape.ll"}, .reason = .emit_output },
        .{ .args = &.{"--verbose-llvm-bc=/tmp/escape.bc"}, .reason = .emit_output },
        .{ .args = &.{ "--cache-dir", "/tmp/escape" }, .reason = .cache_location },
        .{ .args = &.{"--global-cache-dir=/tmp/escape"}, .reason = .cache_location },
        .{ .args = &.{ "--zig-lib-dir", "/tmp/escape" }, .reason = .toolchain_override },
        .{ .args = &.{"--zig-lib=/tmp/escape"}, .reason = .toolchain_override },
        .{ .args = &.{ "--build-file", "/tmp/evil/build.zig" }, .reason = .build_logic_override },
        .{ .args = &.{"--build-runner=/tmp/x.zig"}, .reason = .build_logic_override },
        .{ .args = &.{"--fork=/tmp/dep"}, .reason = .dependency_override },
        .{ .args = &.{ "--fork", "/tmp/dep" }, .reason = .dependency_override },
        .{ .args = &.{ "--sysroot", "/tmp/root" }, .reason = .system_root },
        .{ .args = &.{"--libc=/tmp/libc.txt"}, .reason = .system_root },
        .{ .args = &.{ "--search-prefix", "/tmp/prefix" }, .reason = .system_root },
        .{ .args = &.{ "--system", "/tmp/pkgs" }, .reason = .system_root },
        .{ .args = &.{ "--libc-runtimes", "/tmp/rt" }, .reason = .system_root },
        .{ .args = &.{ "--glibc-runtimes", "/tmp/rt" }, .reason = .system_root },
        // Zig 0.17 `zig build --listen=-` speaks the build server protocol.
        .{ .args = &.{"--listen=-"}, .reason = .compiler_server },
        .{ .args = &.{ "--listen", "-" }, .reason = .compiler_server },
        // The build web interface (Zig 0.16 and 0.17): `--webui=<ip>` serves
        // HTTP on any address, and a bare --fuzz or --time-report implies it.
        .{ .args = &.{"--webui"}, .reason = .network_listener },
        .{ .args = &.{"--webui=0.0.0.0"}, .reason = .network_listener },
        .{ .args = &.{"--webui=::"}, .reason = .network_listener },
        .{ .args = &.{"--webui=127.0.0.1"}, .reason = .network_listener },
        .{ .args = &.{"--fuzz"}, .reason = .network_listener },
        .{ .args = &.{"--time-report"}, .reason = .network_listener },
    };
    for (cases) |case| {
        try expectRejected(.build, case.args, case.args[0], case.reason);
        // A benign token in front does not hide the denied one.
        var with_prefix: [3][]const u8 = undefined;
        with_prefix[0] = "-Doptimize=ReleaseSafe";
        @memcpy(with_prefix[1 .. 1 + case.args.len], case.args);
        try expectRejected(.build, with_prefix[0 .. 1 + case.args.len], case.args[0], case.reason);
    }
}

test "build mode passes benign options and stops checking at the run-step separator" {
    const benign = [_][]const []const u8{
        &.{"-Doptimize=ReleaseSafe"},
        &.{ "--summary", "all" },
        &.{ "install", "test", "-j4" },
        &.{"--release=safe"},
        &.{"--verbose-llvm-ir"},
        &.{ "--seed", "42", "--color", "off" },
        // Zig 0.17 configuration options only print or tune caching.
        &.{"--print-configuration"},
        &.{"--print-configuration-path"},
        &.{"--cache-poison=pure"},
        &.{"-Dprefix-name=/opt/project"},
        &.{ "run", "--", "--prefix", "/tmp/arg-for-the-program" },
        &.{ "run", "--", "-p", "8080" },
        // A fuzz limit does not start the web interface.
        &.{ "test", "--fuzz=10K" },
        &.{"--fuzz=500"},
        &.{ "run", "--", "--webui=0.0.0.0" },
    };
    for (benign) |args| {
        try std.testing.expect(build_flags.check(.build, args) == null);
    }
    // Flags only the compiler understands are not build-runner flags.
    try std.testing.expect(build_flags.check(.build, &.{ "--test-cmd", "x" }) == null);
}

test "build web interface flags are denied wherever they appear before --" {
    // A bounded --fuzz in front does not hide a later web interface flag.
    try expectRejected(.build, &.{ "test", "--fuzz=1K", "--webui=0.0.0.0" }, "--webui=0.0.0.0", .network_listener);
    try expectRejected(.build, &.{ "--summary", "all", "--fuzz", "test" }, "--fuzz", .network_listener);
    const rejection = build_flags.check(.build, &.{"--time-report"}).?;
    try std.testing.expectEqualStrings("--time-report", rejection.flag);
    try std.testing.expect(std.mem.indexOf(u8, rejection.reason.expected(), "--webui") != null);
    try std.testing.expect(std.mem.indexOf(u8, rejection.reason.resolution(), "--fuzz=<limit>") != null);
    try std.testing.expectEqualStrings("network_listener", rejection.reason.code());
    // `zig test --time-report` only reports to --listen clients, which
    // compiler mode already denies; -ffuzz is instrumentation, not a server.
    try std.testing.expect(build_flags.check(.compiler, &.{"--time-report"}) == null);
    try std.testing.expect(build_flags.check(.compiler, &.{"-ffuzz"}) == null);
}

test "compiler mode rejects executor, module, emit, cache, and system flags" {
    const cases = [_]struct { args: []const []const u8, reason: build_flags.Reason }{
        .{ .args = &.{"-femit-bin=/tmp/escape"}, .reason = .emit_output },
        .{ .args = &.{"-femit-docs"}, .reason = .emit_output },
        .{ .args = &.{ "--cache-dir", "cache" }, .reason = .cache_location },
        .{ .args = &.{ "--global-cache-dir", "cache" }, .reason = .cache_location },
        .{ .args = &.{ "--zig-lib-dir", "lib" }, .reason = .toolchain_override },
        .{ .args = &.{"--zig-lib=lib"}, .reason = .toolchain_override },
        .{ .args = &.{ "--test-runner", "runner.zig" }, .reason = .test_executor },
        .{ .args = &.{ "--test-cmd", "sh" }, .reason = .test_executor },
        .{ .args = &.{"--test-cmd-bin"}, .reason = .test_executor },
        .{ .args = &.{"--listen=-"}, .reason = .compiler_server },
        .{ .args = &.{"-Mevil=evil.zig"}, .reason = .module_source },
        .{ .args = &.{ "--sysroot", "root" }, .reason = .system_root },
        .{ .args = &.{ "--libc", "libc.txt" }, .reason = .system_root },
        .{ .args = &.{ "--dynamic-linker", "ld.so" }, .reason = .system_root },
        .{ .args = &.{ "--build-runner", "runner.zig" }, .reason = .build_logic_override },
    };
    for (cases) |case| try expectRejected(.compiler, case.args, case.args[0], case.reason);
}

test "compiler mode confines path operands to the workspace" {
    // Separate-token operands are checked as operands.
    try expectRejected(.compiler, &.{ "-I", "/usr/include" }, "/usr/include", .outside_path_operand);
    try expectRejected(.compiler, &.{ "-I", "../include" }, "../include", .outside_path_operand);
    try expectRejected(.compiler, &.{"/etc/passwd"}, "/etc/passwd", .outside_path_operand);
    try expectRejected(.compiler, &.{"src/../../outside.zig"}, "src/../../outside.zig", .outside_path_operand);
    try expectRejected(.compiler, &.{"C:\\outside\\lib.a"}, "C:\\outside\\lib.a", .outside_path_operand);
    // Glued and inline operands are unwrapped.
    try expectRejected(.compiler, &.{"-I/usr/include"}, "-I/usr/include", .outside_path_operand);
    try expectRejected(.compiler, &.{"-L../lib"}, "-L../lib", .outside_path_operand);
    try expectRejected(.compiler, &.{"-T/tmp/link.ld"}, "-T/tmp/link.ld", .outside_path_operand);
    try expectRejected(.compiler, &.{"--embed-dir=/tmp/assets"}, "--embed-dir=/tmp/assets", .outside_path_operand);
    try expectRejected(.compiler, &.{"-isystem/opt/include"}, "-isystem/opt/include", .outside_path_operand);
    try expectRejected(.compiler, &.{"-l/tmp/libevil.so"}, "-l/tmp/libevil.so", .outside_path_operand);
    try expectRejected(.compiler, &.{"--version-script=../x.map"}, "--version-script=../x.map", .outside_path_operand);

    const benign = [_][]const []const u8{
        &.{ "-I", "include" },
        &.{"-Iinclude"},
        &.{ "-target", "x86_64-linux-gnu" },
        &.{ "-O", "ReleaseFast" },
        &.{"-OReleaseSafe"},
        &.{"-lc"},
        &.{"-DVERSION=\"1.0\""},
        &.{ "--test-filter", "parser handles a..b ranges" },
        &.{"-fno-emit-bin"},
        &.{ "-cflags", "-Wall", "--" },
        &.{"--embed-dir=assets"},
        &.{"--zon"},
    };
    for (benign) |args| {
        if (build_flags.check(.compiler, args)) |rejection| {
            std.debug.print("unexpected rejection of {s}\n", .{rejection.arg});
            return error.TestUnexpectedRejection;
        }
    }
}

test "namesOutsidePath does not treat other long flags as glued operands" {
    try std.testing.expect(!build_flags.namesOutsidePath("--scripting"));
    try std.testing.expect(!build_flags.namesOutsidePath("--library"));
    try std.testing.expect(!build_flags.namesOutsidePath(""));
    try std.testing.expect(build_flags.namesOutsidePath(".."));
    try std.testing.expect(build_flags.namesOutsidePath("--script=/x.ld"));
}

test "mode selection follows the zig subcommand" {
    try std.testing.expectEqual(build_flags.Mode.build, build_flags.modeForKeyword("build", false).?);
    try std.testing.expectEqual(build_flags.Mode.build, build_flags.modeForKeyword("build-test", true).?);
    try std.testing.expectEqual(build_flags.Mode.build, build_flags.modeForKeyword("test", false).?);
    try std.testing.expectEqual(build_flags.Mode.compiler, build_flags.modeForKeyword("test", true).?);
    try std.testing.expectEqual(build_flags.Mode.compiler, build_flags.modeForKeyword("check", true).?);
    try std.testing.expectEqual(build_flags.Mode.compiler, build_flags.modeForKeyword("fmt-check", false).?);
    try std.testing.expect(build_flags.modeForKeyword("rm", false) == null);

    try std.testing.expectEqual(build_flags.Mode.build, build_flags.modeForArgv(&.{ "zig", "build", "test" }));
    try std.testing.expectEqual(build_flags.Mode.compiler, build_flags.modeForArgv(&.{ "zig", "test", "/w/a.zig" }));
    try std.testing.expectEqual(build_flags.Mode.compiler, build_flags.modeForArgv(&.{"zig"}));
}

test "every reason has an expected shape and a resolution" {
    inline for (comptime std.meta.fieldNames(build_flags.Reason)) |field_name| {
        const reason = @field(build_flags.Reason, field_name);
        try std.testing.expect(reason.expected().len > 0);
        try std.testing.expect(reason.resolution().len > 0);
        try std.testing.expectEqualStrings(field_name, reason.code());
    }
}
