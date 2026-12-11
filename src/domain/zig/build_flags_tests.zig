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
}

test "build mode is an allow-list: options the build runner does not define are rejected" {
    // Build mode used to be a deny-list, so anything it had not heard of was
    // forwarded. Flags only the compiler understands, misspellings, and
    // options from a Zig release nobody has reviewed are now refused.
    const unknown = [_][]const u8{
        "--test-cmd",
        "--build-root",
        "--global-cache",
        "--zig",
        "--some-future-path-flag",
        "--some-future-path-flag=/tmp/x",
        "-o",
        "-I/usr/include",
        "-fllvm",
        "-",
        "-j",
        "-jfour",
        "-D",
        "--summary-file=/tmp/x",
    };
    for (unknown) |flag| {
        try expectRejected(.build, &.{flag}, flag, .unsupported_build_flag);
        try expectRejected(.build, &.{ "test", "--summary", "all", flag, "x" }, flag, .unsupported_build_flag);
        // After `--` the token belongs to the program a run step starts.
        try std.testing.expect(build_flags.check(.build, &.{ "run", "--", flag }) == null);
    }
    const rejection = build_flags.check(.build, &.{"--some-future-path-flag"}).?;
    try std.testing.expectEqualStrings("unsupported_build_flag", rejection.reason.code());
    try std.testing.expect(std.mem.indexOf(u8, rejection.reason.resolution(), "build.zig") != null);

    // Every option of the 0.17.1 build runner (lib/compiler/Maker.zig) and the
    // 0.16 `zig build -h` text that cannot name a path stays usable.
    const allowed = [_][]const []const u8{
        &.{ "-h", "--help", "-l", "--list-steps", "--verbose" },
        &.{ "--color", "off", "--color=on", "--summary", "failures" },
        &.{ "--error-style", "minimal", "--multiline-errors", "newline", "--prominent-compile-errors" },
        &.{ "--maxrss", "1073741824", "--skip-oom-steps", "--test-timeout", "30s" },
        &.{ "--release", "--release=fast", "--fetch", "--fetch=needed" },
        &.{ "--watch", "--debounce", "100", "--seed=42", "--seed", "0x2a" },
        &.{ "--build-id", "--build-id=sha1", "--error-limit", "5" },
        &.{ "-fsys=zlib", "-fno-sys=zlib" },
        &.{ "-fwine", "-fno-wine", "-fqemu", "-fno-qemu", "-fwasmtime", "-fno-wasmtime" },
        &.{ "-frosetta", "-fno-rosetta", "-fdarling", "-fno-darling" },
        &.{ "-fallow-so-scripts", "-fno-allow-so-scripts", "-fincremental", "-fno-incremental" },
        &.{ "-freference-trace", "-freference-trace=12", "-fno-reference-trace" },
        &.{ "--debug-log", "link", "--debug-target", "x86_64-linux", "--debug-compile-errors" },
        &.{ "--debug-incremental", "--debug-pkg-config", "--debug-rt", "--debug-rt=safe" },
        &.{ "--verbose-link", "--verbose-air", "--verbose-cc", "--verbose-cimport", "--verbose-llvm-cpu-features" },
        &.{ "-j1", "-j128", "-Dtest-filter=parser", "-Dcpu=baseline" },
    };
    for (allowed) |args| {
        if (build_flags.check(.build, args)) |unexpected| {
            std.debug.print("unexpected rejection of {s}\n", .{unexpected.arg});
            return error.TestUnexpectedRejection;
        }
    }
}

test "build mode consumes the value of --debug-log and --debug-target instead of ending at --" {
    // Regression (H1): `--debug-log` and `--debug-target` are allowed and take
    // the next token as their value whatever it is. Checking used to stop at
    // the `--` while zig read it as the log scope and went on parsing options,
    // so `--prefix /x install` installed outside the workspace.
    try expectRejected(.build, &.{ "--debug-log", "--", "--prefix", "/tmp/escape", "install" }, "--", .build_option_value);
    try expectRejected(.build, &.{ "install", "--debug-log", "--", "--prefix", "/tmp/escape" }, "--", .build_option_value);
    try expectRejected(.build, &.{ "--debug-target", "--", "--webui=0.0.0.0" }, "--", .build_option_value);
    try expectRejected(.build, &.{ "--debug-target", "--", "--pkg-dir", "/tmp/pkgs" }, "--", .build_option_value);
    const rejection = build_flags.check(.build, &.{ "--debug-log", "--", "--prefix", "/tmp/escape" }).?;
    try std.testing.expectEqualStrings("--debug-log", rejection.flag);
    try std.testing.expectEqualStrings("build_option_value", rejection.reason.code());

    // A value that is another option or a response file is refused too, and
    // so is a value-taking option with nothing after it.
    try expectRejected(.build, &.{ "--debug-log", "--prefix", "/tmp/escape" }, "--prefix", .build_option_value);
    try expectRejected(.build, &.{ "--summary", "--verbose" }, "--verbose", .build_option_value);
    try expectRejected(.build, &.{ "--debug-log", "@scopes.rsp" }, "@scopes.rsp", .build_option_value);
    try expectRejected(.build, &.{ "--debug-log", "" }, "", .build_option_value);
    try expectRejected(.build, &.{ "test", "--debug-log" }, "--debug-log", .build_option_value);

    // A real `--` in option position still ends the options: after a switch,
    // after a consumed value, after an inline `=value`, and after a step.
    const separated = [_][]const []const u8{
        &.{ "--verbose", "--", "--prefix", "/tmp/arg-for-the-program" },
        &.{ "--debug-log", "link", "--", "--prefix", "/tmp/arg-for-the-program" },
        &.{ "--color=on", "--", "--prefix", "/tmp/arg-for-the-program" },
        &.{ "run", "--summary", "all", "--", "--webui=0.0.0.0" },
        &.{ "--seed", "42", "--", "-p", "8080" },
    };
    for (separated) |args| {
        if (build_flags.check(.build, args)) |unexpected| {
            std.debug.print("unexpected rejection of {s}\n", .{unexpected.arg});
            return error.TestUnexpectedRejection;
        }
    }
}

/// An independent model of the Zig 0.17.1 build runner's option loop
/// (`lib/compiler/Maker.zig`, `main`), plus the 0.16 `--seed <n>` form: it
/// reports every token the runner parses in option position. Options listed
/// in `value_options` take the next token as their value whatever it is; a
/// standalone `--` in option position hands the rest to run steps.
const MakerModel = struct {
    const value_options = [_][]const u8{
        "--system",       "--color",            "--search-prefix",  "--cache-dir",
        "--pkg-dir",      "--fork",             "-p",               "--prefix",
        "--build-file",   "--prefix-lib-dir",   "--prefix-exe-dir", "--prefix-include-dir",
        "--sysroot",      "--maxrss",           "--test-timeout",   "--libc",
        "--error-style",  "--multiline-errors", "--summary",        "--debounce",
        "--debug-target", "--debug-log",        "--libc-runtimes",  "--glibc-runtimes",
        "--error-limit",  "--seed",
    };

    /// Options that move work outside the workspace or open a listener when
    /// the runner parses them: what the policy exists to keep from zig.
    const dangerous = [_][]const u8{
        "--prefix", "-p", "--cache-dir", "--pkg-dir", "--build-file", "--sysroot", "--webui=0.0.0.0", "--webui", "--fuzz", "--listen=-",
    };

    fn takesValue(arg: []const u8) bool {
        for (value_options) |option| if (std.mem.eql(u8, arg, option)) return true;
        return false;
    }

    fn isDangerous(arg: []const u8) bool {
        for (dangerous) |option| if (std.mem.eql(u8, arg, option)) return true;
        return false;
    }

    /// Returns the first dangerous option the runner would parse, or null.
    fn firstDangerousOption(args: []const []const u8) ?[]const u8 {
        var index: usize = 0;
        while (index < args.len) : (index += 1) {
            const arg = args[index];
            if (arg.len == 0 or arg[0] != '-') continue;
            if (std.mem.eql(u8, arg, "--")) return null;
            if (isDangerous(arg)) return arg;
            if (takesValue(arg)) index += 1;
        }
        return null;
    }
};

test "build mode never forwards a token the build runner parses as a dangerous option" {
    // Every option of the 0.17.1 build runner (and the 0.16 bare --seed),
    // allowed or not, followed by every three-token tail over an alphabet of
    // separators, denied options, operands, and allowed options. Whatever
    // the policy lets through must not reach the runner's option parser as a
    // path-taking or listener option.
    const leaders = [_][]const u8{
        "-h",                  "--help",                "-l",                         "--list-steps",
        "--verbose",           "--color",               "--color=on",                 "--summary",
        "--error-style",       "--multiline-errors",    "--maxrss",                   "--skip-oom-steps",
        "--test-timeout",      "--release",             "--release=safe",             "--fetch",
        "--fetch=all",         "--watch",               "--debounce",                 "--fuzz=1K",
        "--seed",              "--seed=7",              "--build-id",                 "--build-id=fast",
        "--error-limit",       "--print-configuration", "--print-configuration-path", "--cache-poison",
        "--cache-poison=pure", "-fsys=zlib",            "-fno-sys=zlib",              "-fwine",
        "-fno-qemu",           "-fincremental",         "-freference-trace",          "-freference-trace=3",
        "--debug-log",         "--debug-target",        "--debug-compile-errors",     "--debug-incremental",
        "--debug-pkg-config",  "--debug-rt",            "--debug-rt=safe",            "--verbose-link",
        "--verbose-air",       "--verbose-cc",          "--verbose-llvm-ir",          "-j4",
        "-Dname=value",        "--system",              "--search-prefix",            "--cache-dir",
        "--pkg-dir",           "--fork",                "-p",                         "--prefix",
        "--build-file",        "--prefix-lib-dir",      "--sysroot",                  "--libc",
        "--libc-runtimes",     "--webui",               "--time-report",              "--fuzz",
        "--",                  "install",
    };
    const alphabet = [_][]const u8{ "--", "--prefix", "/tmp/escape", "install", "--webui=0.0.0.0", "@args.rsp", "-Dx=1", "--verbose", "--summary", "all", "--debug-log", "-p" };
    var forwarded: usize = 0;
    for (leaders) |leader| {
        for (alphabet) |a| {
            for (alphabet) |b| {
                for (alphabet) |c| {
                    const args = [_][]const u8{ leader, a, b, c };
                    if (build_flags.check(.build, &args) != null) continue;
                    forwarded += 1;
                    if (MakerModel.firstDangerousOption(&args)) |option| {
                        std.debug.print("forwarded {s} {s} {s} {s}; the runner parses {s}\n", .{ leader, a, b, c, option });
                        return error.TestDangerousOptionForwarded;
                    }
                }
            }
        }
    }
    // The walk is not vacuous: benign sequences are still forwarded.
    try std.testing.expect(forwarded > 1000);
}

test "build mode denies --pkg-dir and every other path-taking build option" {
    // `--pkg-dir` is parsed by the 0.17 build runner but is not in
    // `zig build -h`, so the previous deny-list missed it.
    try expectRejected(.build, &.{ "--pkg-dir", "/tmp/pkgs" }, "--pkg-dir", .dependency_override);
    try expectRejected(.build, &.{"--pkg-dir=/tmp/pkgs"}, "--pkg-dir=/tmp/pkgs", .dependency_override);
    try expectRejected(.build, &.{ "test", "--summary", "all", "--pkg-dir", "../pkgs" }, "--pkg-dir", .dependency_override);
    try expectRejected(.compiler, &.{ "--pkg-dir", "pkgs" }, "--pkg-dir", .dependency_override);
    const rejection = build_flags.check(.build, &.{ "--pkg-dir", "/tmp/pkgs" }).?;
    try std.testing.expect(std.mem.indexOf(u8, rejection.reason.expected(), "--pkg-dir") != null);

    // Every option of `zig build` (0.16 front end and build runner, 0.17.1
    // Maker.zig) whose operand is a path, a file, or a listen address. None
    // may be forwarded in either operand form.
    const path_taking = [_][]const u8{
        "-p",
        "--prefix",
        "--prefix-lib-dir",
        "--prefix-exe-dir",
        "--prefix-include-dir",
        "--cache-dir",
        "--global-cache-dir",
        "--pkg-dir",
        "--build-file",
        "--build-runner",
        "--zig-lib-dir",
        "--zig-lib",
        "--fork",
        "--sysroot",
        "--libc",
        "--search-prefix",
        "--system",
        "--libc-runtimes",
        "--glibc-runtimes",
        "--listen",
        "--webui",
        "--verbose-llvm-bc",
    };
    for (path_taking) |flag| {
        var inline_buf: [64]u8 = undefined;
        const inline_form = try std.fmt.bufPrint(&inline_buf, "{s}=/tmp/escape", .{flag});
        try std.testing.expect(build_flags.check(.build, &.{inline_form}) != null);
        try std.testing.expect(build_flags.check(.build, &.{ "test", inline_form }) != null);
        if (std.mem.eql(u8, flag, "--verbose-llvm-bc")) continue;
        try std.testing.expect(build_flags.check(.build, &.{ flag, "/tmp/escape" }) != null);
    }
}

test "response files are rejected in every mode and position" {
    // `@file` makes zig (and clang, inside -cflags) read more arguments from
    // the file after this policy has run, so none of the rules would apply
    // to what the file contains.
    try expectRejected(.compiler, &.{"@args.rsp"}, "@args.rsp", .response_file);
    try expectRejected(.compiler, &.{"@/tmp/args.rsp"}, "@/tmp/args.rsp", .response_file);
    try expectRejected(.compiler, &.{ "-O", "ReleaseFast", "@args.rsp" }, "@args.rsp", .response_file);
    try expectRejected(.compiler, &.{ "--", "@args.rsp" }, "@args.rsp", .response_file);
    try expectRejected(.compiler, &.{ "-cflags", "-Wall", "@cflags.rsp", "--" }, "@cflags.rsp", .response_file);
    try expectRejected(.build, &.{"@args.rsp"}, "@args.rsp", .response_file);
    try expectRejected(.build, &.{ "test", "--summary", "all", "@args.rsp" }, "@args.rsp", .response_file);
    const rejection = build_flags.check(.compiler, &.{"@args.rsp"}).?;
    try std.testing.expectEqualStrings("response_file", rejection.reason.code());
    try std.testing.expectEqualStrings("@file", rejection.flag);
    // An `@` inside a token is an ordinary character.
    try std.testing.expect(build_flags.check(.compiler, &.{ "--test-filter", "user@example" }) == null);
    try std.testing.expect(build_flags.check(.build, &.{"-Dcontact=user@example"}) == null);
    // After `--` a build token is an argument of the program a run step starts.
    try std.testing.expect(build_flags.check(.build, &.{ "run", "--", "@config" }) == null);
}

test "cflags passthrough is held to the vetted clang set" {
    // Everything between -cflags and -- reaches clang verbatim. These all
    // name a file clang would read or write wherever the caller points it.
    const denied = [_][]const []const u8{
        &.{"-ftime-trace=/tmp/escape.json"},
        &.{"-ftime-trace"},
        &.{"-include/etc/hostname"},
        &.{ "-include", "/etc/hostname" },
        &.{ "-include", "../outside.h" },
        &.{"-imacros/etc/hostname"},
        &.{"-I/usr/include"},
        &.{ "-I", "../include" },
        &.{"-isystem/opt/include"},
        &.{ "-isysroot", "/" },
        &.{"-include-pch"},
        &.{ "-o", "/tmp/escape.o" },
        &.{"-o/tmp/escape.o"},
        &.{ "-MF", "/tmp/escape.d" },
        &.{"-MD"},
        &.{"-MMD"},
        &.{"-fprofile-instr-generate=/tmp/escape.profraw"},
        &.{"-fprofile-use=/tmp/x.profdata"},
        &.{"-fplugin=/tmp/evil.so"},
        &.{"-fpass-plugin=/tmp/evil.so"},
        &.{"-fsanitize-ignorelist=/etc/passwd"},
        &.{"-fcrash-diagnostics-dir=/tmp/escape"},
        &.{"-foptimization-record-file=/tmp/escape.yaml"},
        &.{"-fmodules-cache-path=/tmp/escape"},
        &.{"-fstack-usage"},
        &.{"-fvisibility=/tmp/x"},
        &.{"-specs=/tmp/specs"},
        &.{"-B/tmp/bin"},
        &.{"--config=/tmp/clang.cfg"},
        &.{ "--config", "clang.cfg" },
        &.{ "-Xclang", "-load" },
        &.{ "-mllvm", "--info-output-file=/tmp/escape" },
        &.{"-march=../../x"},
        &.{"-Wp,-MD,/tmp/escape.d"},
        &.{"-Wa,-o,/tmp/escape.o"},
        &.{"-Wl,-o,/tmp/escape"},
        &.{"-working-directory=/tmp"},
        &.{"--sysroot=/"},
        &.{"-std=../x"},
        &.{"source.c"},
        &.{"/etc/passwd"},
        &.{"-"},
        &.{ "-D", "-o" },
    };
    for (denied) |tokens| {
        var args: [4][]const u8 = undefined;
        args[0] = "-cflags";
        @memcpy(args[1 .. 1 + tokens.len], tokens);
        args[1 + tokens.len] = "--";
        const rejection = build_flags.check(.compiler, args[0 .. 2 + tokens.len]) orelse {
            std.debug.print("expected rejection of cflag {s}\n", .{tokens[0]});
            return error.TestExpectedRejection;
        };
        try std.testing.expectEqual(build_flags.Reason.cflags_passthrough, rejection.reason);
        try std.testing.expectEqualStrings("-cflags", rejection.flag);
        // The same tokens without the terminating `--`, and behind a vetted flag.
        try std.testing.expect(build_flags.check(.compiler, args[0 .. 1 + tokens.len]) != null);
        var behind: [6][]const u8 = undefined;
        behind[0] = "-cflags";
        behind[1] = "-Wall";
        @memcpy(behind[2 .. 2 + tokens.len], tokens);
        behind[2 + tokens.len] = "--";
        try std.testing.expect(build_flags.check(.compiler, behind[0 .. 3 + tokens.len]) != null);
    }
    // The resource-compiler passthrough has no vetted set at all.
    try expectRejected(.compiler, &.{ "-rcflags", "/fo", "out.res", "--" }, "-rcflags", .cflags_passthrough);

    const allowed = [_][]const []const u8{
        &.{ "-cflags", "--" },
        &.{ "-cflags", "-Wall", "-Wextra", "-Werror=implicit-function-declaration", "-Wno-unused", "-w", "--" },
        &.{ "-cflags", "-DNDEBUG", "-DVERSION=\"1.0\"", "-D", "FEATURE=1", "-UOLD", "-U", "OLDER", "--" },
        &.{ "-cflags", "-O2", "-Os", "-std=c11", "--std=gnu++20", "-stdlib=libc++", "-x", "c", "-xc++", "--" },
        &.{ "-cflags", "-g", "-g3", "-gdwarf-4", "-gline-tables-only", "-gz=zlib", "--" },
        &.{ "-cflags", "-march=native", "-mcpu=cortex-a53+crc", "-msse4.2", "-mno-avx", "-m32", "--" },
        &.{ "-cflags", "-fPIC", "-fno-rtti", "-fno-exceptions", "-fstack-protector-strong", "-fwrapv", "--" },
        &.{ "-cflags", "-fsanitize=address,undefined", "-fno-sanitize=vptr", "-fvisibility=hidden", "--" },
        &.{ "-cflags", "-fdebug-prefix-map=/build/src=.", "-fmacro-prefix-map=/build/=", "--" },
        &.{ "-cflags", "-Iinclude", "-I", "vendor/include", "-isystem", "third_party", "-include", "src/config.h", "--" },
        &.{ "-cflags", "-pedantic", "-pthread", "-nostdinc", "--", "-O", "ReleaseFast" },
    };
    for (allowed) |args| {
        if (build_flags.check(.compiler, args)) |unexpected| {
            std.debug.print("unexpected rejection of {s}\n", .{unexpected.arg});
            return error.TestUnexpectedRejection;
        }
    }
    // The zig rules apply again after the terminating `--`.
    try expectRejected(.compiler, &.{ "-cflags", "-Wall", "--", "/etc/passwd" }, "/etc/passwd", .outside_path_operand);
    try expectRejected(.compiler, &.{ "-cflags", "-Wall", "--", "-femit-bin=x" }, "-femit-bin=x", .emit_output);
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
