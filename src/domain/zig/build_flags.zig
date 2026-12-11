//! Policy for caller-supplied arguments that zigars forwards to the configured
//! `zig` binary (the free-form `args` field of zig_build, zig_test,
//! zig_explain_errors, zigars_job_start, and similar tools).
//!
//! There is no shell on this surface, so tokens cannot inject commands. They
//! can still inject *flags*, and some Zig flags move work outside the
//! workspace sandbox the rest of zigars enforces:
//!
//! - they choose where zig writes (install prefix, `-femit-*`, cache dirs,
//!   `--verbose-llvm-ir=<file>`),
//! - they replace the code zig runs or compiles (build file, build runner,
//!   `--fork`, zig lib dir, test runner/command, `-M` module roots, dynamic
//!   linker),
//! - they re-root what a compile resolves against (sysroot, libc file, search
//!   prefixes, system package dir, libc runtimes),
//! - they open a network listener (the `zig build` web interface, which
//!   `--webui=<ip>` binds to any address), or
//! - in direct compiler commands, they name a path outside the workspace
//!   (absolute operands or `..` components),
//! - they pull more arguments from a file (`@file` response files, which zig
//!   and clang expand only after this check has run), or
//! - they hand tokens to another program's parser (`-cflags ... --` goes to
//!   clang verbatim, `-rcflags ... --` to the resource compiler).
//!
//! Those are rejected. The two modes differ in how everything else is treated:
//!
//! - `zig build` has a small, closed option set (`lib/compiler/Maker.zig` in
//!   0.17; the front end plus the build runner in 0.16), so build mode is an
//!   allow-list: a `-` token must be a known build option that cannot name a
//!   path (`build_allowed_flags`), a `-D` project option, or `-j<N>`. Step
//!   names pass through. An allowed option that takes the next token as its
//!   value (`--summary all`, `--debug-log <scope>`) consumes that token here
//!   too, exactly as the build runner does, and the value must be a plain
//!   word: the runner would read `--`, another option, or `@file` there as
//!   the value, and checking must not lose track of which tokens zig parses
//!   as options.
//! - Direct compiler commands accept hundreds of flags, so compiler mode stays
//!   a deny-list plus the path-operand check, with one exception: tokens
//!   between `-cflags` and its `--` must be on a vetted clang allow-list.
//!
//! This module is pure: callers map a Rejection onto their own error shape.
const std = @import("std");

/// How zig parses the forwarded tokens.
pub const Mode = enum {
    /// `zig build [steps] [args]` (including `zig build test`). The build
    /// runner treats everything after a standalone `--` in option position
    /// as arguments for run steps, so checking stops there.
    build,
    /// Direct compiler subcommands: `zig test <file>`, `zig ast-check`,
    /// `zig fmt --check`, `zig translate-c`. Every token is checked, and path
    /// operands must stay workspace-relative.
    compiler,

    /// Stable lowercase label for reports.
    pub fn text(self: Mode) []const u8 {
        return @tagName(self);
    }
};

/// Why a token was rejected; drives the error text callers report.
pub const Reason = enum {
    install_output,
    emit_output,
    cache_location,
    toolchain_override,
    build_logic_override,
    dependency_override,
    test_executor,
    compiler_server,
    network_listener,
    module_source,
    system_root,
    outside_path_operand,
    response_file,
    unsupported_build_flag,
    build_option_value,
    cflags_passthrough,

    /// Stable snake_case code for structured results.
    pub fn code(self: Reason) []const u8 {
        return @tagName(self);
    }

    /// Short description of the accepted shape, used as the `expected` field
    /// of an invalid-argument error.
    pub fn expected(self: Reason) []const u8 {
        return switch (self) {
            .install_output => "zig arguments that keep install output in the workspace (no --prefix, -p, or --prefix-*-dir)",
            .emit_output => "zig arguments that do not redirect emitted files (no -femit-* or --verbose-llvm-*=<file>)",
            .cache_location => "zig arguments that keep the configured cache directories (no --cache-dir or --global-cache-dir)",
            .toolchain_override => "zig arguments that keep the configured Zig toolchain (no --zig-lib-dir or --zig-lib)",
            .build_logic_override => "zig arguments that run the workspace build.zig (no --build-file or --build-runner)",
            .dependency_override => "zig arguments that resolve dependencies from build.zig.zon (no --fork or --pkg-dir)",
            .test_executor => "zig arguments that run tests with the default runner (no --test-runner, --test-cmd, or --test-cmd-bin)",
            .compiler_server => "zig arguments without the compiler server protocol (no --listen)",
            .network_listener => "zig build arguments that do not start the build web interface (no --webui, --webui=<ip>, --fuzz without a limit, or --time-report)",
            .module_source => "zig arguments without -M module roots",
            .system_root => "zig arguments that keep the host system integration (no --sysroot, --libc, --search-prefix, --system, --libc-runtimes, or --dynamic-linker)",
            .outside_path_operand => "workspace-relative path operands without '..' components",
            .response_file => "zig arguments spelled out in full (no @file response files)",
            .unsupported_build_flag => "zig build steps, -D project options, and build options that cannot name a path (for example --summary, --release, --color, --verbose, -j<N>, -fno-sys=<name>)",
            .build_option_value => "a plain value as the next token after a zig build option that takes one (for example --summary all, --debug-log <scope>), not --, another option, an @file, or nothing",
            .cflags_passthrough => "C flags from the vetted set between -cflags and -- (-D, -U, -W, -O, -std=, -g, -m, common -f options, workspace-relative -I/-isystem/-include), and no -rcflags",
        };
    }

    /// Actionable next step for the caller.
    pub fn resolution(self: Reason) []const u8 {
        return switch (self) {
            .install_output => "zigars keeps build output inside the workspace. Drop the install-prefix flag and use the default zig-out, or set install directories in build.zig.",
            .emit_output => "Drop the flag; configure emitted artifacts in build.zig so they land under zig-out or the workspace cache.",
            .cache_location => "Drop the cache-directory flag. zigars uses the workspace .zig-cache and the global cache from the server environment (ZIG_GLOBAL_CACHE_DIR).",
            .toolchain_override => "Drop the flag and restart zigars with --zig-path pointing at the intended Zig toolchain.",
            .build_logic_override => "Drop the flag; zigars runs the workspace build.zig with the toolchain's own build runner.",
            .dependency_override => "Drop the flag; declare local overrides as path dependencies inside the workspace build.zig.zon and let zig keep fetched packages in its default package directory.",
            .test_executor => "Drop the flag; configure custom test runners or emulators in build.zig and run them with zig_test without a file.",
            .compiler_server => "Drop --listen; zigars captures compiler and build output itself.",
            .network_listener => "Drop the flag. --webui starts an HTTP server (on any address given with --webui=<ip>), and --fuzz without a limit and --time-report both imply it. For bounded fuzzing pass --fuzz=<limit>, for example --fuzz=10K.",
            .module_source => "Drop -M; declare modules in build.zig and run zig_test without a file.",
            .system_root => "Drop the flag; configure system integration in build.zig or start zigars in an environment that already provides it.",
            .outside_path_operand => "Pass workspace-relative paths without '..' components; forwarded zig arguments may not name files outside the workspace.",
            .response_file => "Pass the arguments themselves. A token starting with '@' makes zig (and clang) read more arguments from that file, which would bypass this argument policy.",
            .unsupported_build_flag => "Drop the flag, or put it after a standalone -- if it is meant for the program a run step starts. zigars forwards only build options it knows cannot name a path; configure anything else in build.zig.",
            .build_option_value => "Give the option its value as the next token, or drop the option. The build runner reads the token after it as the value even when that token is -- or another flag, so zigars refuses such a value rather than forward tokens zig would parse differently than it checked them.",
            .cflags_passthrough => "Drop the C flag. zigars forwards only C flags that cannot name a file outside the workspace; set other C compiler flags in build.zig and run zig_build or zig_test without a file.",
        };
    }
};

/// A rejected token. `arg` borrows the caller's argument slice; `flag` is a
/// static canonical flag name (or "path operand").
pub const Rejection = struct {
    arg: []const u8,
    flag: []const u8,
    reason: Reason,
    mode: Mode,
};

/// How a rule matches a token.
const Match = enum {
    /// Only the bare `--flag`; `--flag=value` is a different, allowed form.
    exact,
    /// `--flag` or `--flag=value` (operand space-separated or inline).
    exact_or_inline,
    /// Only `--flag=value`; the bare flag is harmless (for example
    /// `--verbose-llvm-ir` prints to stderr, `--verbose-llvm-ir=f` writes `f`).
    inline_only,
    /// Any token starting with the flag (`-femit-bin=x`, `-Mname=src`).
    prefix,
};

/// Which modes a rule applies to.
const Modes = struct {
    build: bool = false,
    compiler: bool = false,

    fn has(self: Modes, mode: Mode) bool {
        return switch (mode) {
            .build => self.build,
            .compiler => self.compiler,
        };
    }
};

const both: Modes = .{ .build = true, .compiler = true };
const build_only: Modes = .{ .build = true };
const compiler_only: Modes = .{ .compiler = true };

/// One denied flag.
const Rule = struct {
    flag: []const u8,
    match: Match,
    reason: Reason,
    modes: Modes,
};

/// Every denied flag, checked in order. Spellings come from `zig build -h`,
/// `zig test -h`, and the build runner's option parser for Zig 0.16 and 0.17
/// (0.17 renamed `--zig-lib-dir` to `--zig-lib=`, added `--fork <path>` and
/// the undocumented `--pkg-dir <path>`, and gave `zig build` a `--listen=-`
/// build server; both spellings are listed). In build mode these rules only
/// choose the reason reported for a known-dangerous flag: every other `-`
/// token still has to be on `build_allowed_flags`. The build
/// web interface is denied in both versions: `--webui[=ip]` serves HTTP on the
/// given address, and a bare `--fuzz` or `--time-report` implies `--webui`
/// and keeps the build runner serving until the tool timeout.
const rules = [_]Rule{
    // Install output (`zig build -h`: "-p, --prefix [path]").
    .{ .flag = "--prefix", .match = .exact_or_inline, .reason = .install_output, .modes = build_only },
    .{ .flag = "-p", .match = .exact_or_inline, .reason = .install_output, .modes = build_only },
    .{ .flag = "--prefix-lib-dir", .match = .exact_or_inline, .reason = .install_output, .modes = build_only },
    .{ .flag = "--prefix-exe-dir", .match = .exact_or_inline, .reason = .install_output, .modes = build_only },
    .{ .flag = "--prefix-include-dir", .match = .exact_or_inline, .reason = .install_output, .modes = build_only },
    // Emitted files.
    .{ .flag = "-femit-", .match = .prefix, .reason = .emit_output, .modes = both },
    .{ .flag = "--verbose-llvm-ir", .match = .inline_only, .reason = .emit_output, .modes = both },
    .{ .flag = "--verbose-llvm-bc", .match = .inline_only, .reason = .emit_output, .modes = both },
    // Cache locations.
    .{ .flag = "--cache-dir", .match = .exact_or_inline, .reason = .cache_location, .modes = both },
    .{ .flag = "--global-cache-dir", .match = .exact_or_inline, .reason = .cache_location, .modes = both },
    // Toolchain library (0.16 `--zig-lib-dir`, 0.17 `--zig-lib=`).
    .{ .flag = "--zig-lib-dir", .match = .exact_or_inline, .reason = .toolchain_override, .modes = both },
    .{ .flag = "--zig-lib", .match = .exact_or_inline, .reason = .toolchain_override, .modes = both },
    // Build logic: an arbitrary build.zig or build runner runs arbitrary code.
    .{ .flag = "--build-file", .match = .exact_or_inline, .reason = .build_logic_override, .modes = both },
    .{ .flag = "--build-runner", .match = .exact_or_inline, .reason = .build_logic_override, .modes = both },
    // Dependency source override (`--fork=[path]`, 0.17 also `--fork [path]`).
    .{ .flag = "--fork", .match = .exact_or_inline, .reason = .dependency_override, .modes = both },
    // Package directory override (0.17 `zig build --pkg-dir <path>`, absent
    // from `zig build -h`): dependencies are read from, and fetched into, an
    // arbitrary directory.
    .{ .flag = "--pkg-dir", .match = .exact_or_inline, .reason = .dependency_override, .modes = both },
    // Test execution: a custom runner or wrapper command runs arbitrary programs.
    .{ .flag = "--test-runner", .match = .exact_or_inline, .reason = .test_executor, .modes = compiler_only },
    .{ .flag = "--test-cmd", .match = .exact_or_inline, .reason = .test_executor, .modes = compiler_only },
    .{ .flag = "--test-cmd-bin", .match = .exact_or_inline, .reason = .test_executor, .modes = compiler_only },
    // Compiler server protocol (stdio or a TCP listener), and the Zig 0.17
    // `zig build --listen=-` build server protocol on stdio.
    .{ .flag = "--listen", .match = .exact_or_inline, .reason = .compiler_server, .modes = both },
    // The `zig build` web interface: an HTTP listener on loopback for a bare
    // `--webui`, or on any address for `--webui=<ip>` (for example 0.0.0.0).
    // `--fuzz` without `=<limit>` and `--time-report` imply `--webui`;
    // `--fuzz=<limit>` does not and passes through. (`zig test --time-report`
    // only reports to `--listen` clients, which compiler mode already denies.)
    .{ .flag = "--webui", .match = .exact_or_inline, .reason = .network_listener, .modes = build_only },
    .{ .flag = "--fuzz", .match = .exact, .reason = .network_listener, .modes = build_only },
    .{ .flag = "--time-report", .match = .exact_or_inline, .reason = .network_listener, .modes = build_only },
    // Module roots at arbitrary paths (`-M[name][=src]`).
    .{ .flag = "-M", .match = .prefix, .reason = .module_source, .modes = compiler_only },
    // System integration that re-roots compilation, linking, or package lookup.
    .{ .flag = "--sysroot", .match = .exact_or_inline, .reason = .system_root, .modes = both },
    .{ .flag = "--libc", .match = .exact_or_inline, .reason = .system_root, .modes = both },
    .{ .flag = "--search-prefix", .match = .exact_or_inline, .reason = .system_root, .modes = both },
    .{ .flag = "--system", .match = .exact_or_inline, .reason = .system_root, .modes = both },
    .{ .flag = "--libc-runtimes", .match = .exact_or_inline, .reason = .system_root, .modes = both },
    .{ .flag = "--glibc-runtimes", .match = .exact_or_inline, .reason = .system_root, .modes = both },
    .{ .flag = "--dynamic-linker", .match = .exact_or_inline, .reason = .system_root, .modes = compiler_only },
};

/// Compiler flags whose operand may be glued to the flag (`-Idir`, `-Tfile`)
/// or given inline (`--embed-dir=dir`). A separate-token operand (`-I dir`) is
/// checked as an ordinary operand. Each glued/inline operand must be a
/// workspace-relative path.
const glued_path_flags = [_][]const u8{
    "-I",
    "-isystem",
    "-idirafter",
    "-iframework",
    "-iframeworkwithsysroot",
    "--embed-dir",
    "-L",
    "--library-directory",
    "-l",
    "--library",
    "-needed-l",
    "-weak-l",
    "-F",
    "-rpath",
    "-T",
    "--script",
    "--version-script",
};

/// Returns the first rejected token in `args` for `mode`, or null when every
/// token may be forwarded. `args` are the caller's extra tokens only (not the
/// zigars-built `zig build`/`zig test <file>` prefix).
pub fn check(mode: Mode, args: []const []const u8) ?Rejection {
    return switch (mode) {
        .build => checkBuild(args),
        .compiler => checkCompiler(args),
    };
}

/// Build mode: the deny rules pick a specific reason for known-dangerous
/// flags, then every other `-` token must be on the allow-list. The tokens are
/// walked the way the build runner's option loop walks them (Zig 0.17.1
/// `lib/compiler/Maker.zig`): an allowed option that takes a separate value
/// consumes the next token, and a standalone `--` ends the options only where
/// an option could stand. Everything after that `--` goes to the programs run
/// steps start (`run_args`), which zig itself never parses, so checking stops
/// there.
fn checkBuild(args: []const []const u8) ?Rejection {
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) return null;
        if (isResponseFile(arg)) return .{ .arg = arg, .flag = "@file", .reason = .response_file, .mode = .build };
        if (deniedRule(.build, arg)) |rule| return .{ .arg = arg, .flag = rule.flag, .reason = rule.reason, .mode = .build };
        // Anything else that does not start with `-` is a step name.
        if (arg.len == 0 or arg[0] != '-') continue;
        if (!buildFlagAllowed(arg)) {
            return .{ .arg = arg, .flag = "build option", .reason = .unsupported_build_flag, .mode = .build };
        }
        const value_flag = buildValueFlag(arg) orelse continue;
        // The build runner takes the next token as this option's value
        // whatever it is. A value of `--` used to end checking here while zig
        // went on parsing options (`--debug-log -- --prefix /x`).
        index += 1;
        if (index == args.len) return .{ .arg = arg, .flag = value_flag, .reason = .build_option_value, .mode = .build };
        const value = args[index];
        if (!buildOptionValuePlain(value)) return .{ .arg = value, .flag = value_flag, .reason = .build_option_value, .mode = .build };
    }
    return null;
}

/// Compiler mode: every token is checked, including the ones after `--`.
/// Tokens between `-cflags` and its terminating `--` go to clang verbatim, so
/// they are held to the clang allow-list instead of the zig rules.
fn checkCompiler(args: []const []const u8) ?Rejection {
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (isResponseFile(arg)) return .{ .arg = arg, .flag = "@file", .reason = .response_file, .mode = .compiler };
        if (std.mem.eql(u8, arg, "-rcflags")) return .{ .arg = arg, .flag = "-rcflags", .reason = .cflags_passthrough, .mode = .compiler };
        if (std.mem.eql(u8, arg, "-cflags")) {
            // Leaves `index` on the terminating `--` (or at the end).
            index += 1;
            while (index < args.len and !std.mem.eql(u8, args[index], "--")) {
                const consumed = cflagTokens(args[index..]) orelse {
                    const reason: Reason = if (isResponseFile(args[index])) .response_file else .cflags_passthrough;
                    return .{ .arg = args[index], .flag = "-cflags", .reason = reason, .mode = .compiler };
                };
                index += consumed;
            }
            continue;
        }
        if (deniedRule(.compiler, arg)) |rule| return .{ .arg = arg, .flag = rule.flag, .reason = rule.reason, .mode = .compiler };
        if (namesOutsidePath(arg)) {
            return .{ .arg = arg, .flag = "path operand", .reason = .outside_path_operand, .mode = .compiler };
        }
    }
    return null;
}

/// True for a response-file token (`@args.rsp`). zig expands these for
/// compiler commands and clang expands them again inside `-cflags`, in both
/// cases after this policy has looked at the token.
fn isResponseFile(arg: []const u8) bool {
    return arg.len > 0 and arg[0] == '@';
}

/// Every `zig build` option that may be forwarded, by name (the part before
/// any `=`). Taken from the option parser of the Zig 0.17.1 build runner
/// (`lib/compiler/Maker.zig`) and the 0.16 `zig build -h` text; none of them
/// takes a path. Options that take a path, replace build logic, or open a
/// listener are in `rules` and are rejected with their own reason before this
/// list is consulted. Anything not listed is rejected as
/// `unsupported_build_flag`, so a build option added by a later Zig release is
/// refused until it has been reviewed.
const build_allowed_flags = [_][]const u8{
    // General.
    "-h",
    "--help",
    "-l",
    "--list-steps",
    "--verbose",
    "--color",
    "--summary",
    "--error-style",
    "--multiline-errors",
    "--prominent-compile-errors",
    "--maxrss",
    "--skip-oom-steps",
    "--test-timeout",
    "--release",
    "--fetch",
    "--watch",
    "--debounce",
    // `--fuzz=<limit>` only; the bare form is denied in `rules`.
    "--fuzz",
    "--seed",
    "--build-id",
    "--error-limit",
    // Configuration cache (0.17).
    "--print-configuration",
    "--print-configuration-path",
    "--cache-poison",
    // Named system integrations (no path; `--system <dir>` is denied).
    "-fsys",
    "-fno-sys",
    // Running foreign binaries.
    "-fwine",
    "-fno-wine",
    "-fqemu",
    "-fno-qemu",
    "-fwasmtime",
    "-fno-wasmtime",
    "-frosetta",
    "-fno-rosetta",
    "-fdarling",
    "-fno-darling",
    "-fallow-so-scripts",
    "-fno-allow-so-scripts",
    // Compilation behaviour and diagnostics.
    "-fincremental",
    "-fno-incremental",
    "-freference-trace",
    "-fno-reference-trace",
    "--debug-log",
    "--debug-target",
    "--debug-compile-errors",
    "--debug-incremental",
    "--debug-pkg-config",
    "--debug-rt",
    "--verbose-link",
    "--verbose-air",
    "--verbose-cc",
    "--verbose-cimport",
    "--verbose-llvm-cpu-features",
    // The bare form prints to stderr; `=<file>` is denied in `rules`.
    "--verbose-llvm-ir",
};

/// Allowed build options whose bare spelling takes the next token as its
/// value. Zig 0.17.1 `lib/compiler/Maker.zig` reads it with `nextEnumArg`
/// (`--color`, `--summary`, `--error-style`, `--multiline-errors`),
/// `nextArgOrFatal` (`--maxrss`, `--test-timeout`, `--error-limit`,
/// `--debug-target`, `--debug-log`), or `nextArg` (`--debounce`); the 0.16
/// front end and build runner also read `--seed <n>` this way (0.17 accepts
/// only `--seed=<n>` and rejects the bare form). None of them checks that the
/// token is not `--` or another option. Every other allowed option is a
/// single token: either a switch or an `=value` form. The path-taking options
/// that also consume a value (`--prefix`, `--cache-dir`, ...) are denied
/// before this list matters.
const build_value_flags = [_][]const u8{
    "--color",
    "--summary",
    "--error-style",
    "--multiline-errors",
    "--maxrss",
    "--test-timeout",
    "--debounce",
    "--error-limit",
    "--debug-log",
    "--debug-target",
    "--seed",
};

comptime {
    @setEvalBranchQuota(20_000);
    // A value-taking option must also be allowed, or its value would never be reached.
    for (build_value_flags) |value_flag| {
        if (!buildFlagAllowed(value_flag)) @compileError("build_value_flags entry is not allowed: " ++ value_flag);
    }
}

/// Returns the static `build_value_flags` entry when `arg` is the bare
/// spelling of an option that takes the next token as its value, or null.
fn buildValueFlag(arg: []const u8) ?[]const u8 {
    for (build_value_flags) |flag| {
        if (std.mem.eql(u8, arg, flag)) return flag;
    }
    return null;
}

/// True for an option value the build runner cannot read as anything but a
/// value: non-empty, not `--` or another option, and not a response file. No
/// value of an allowed option (an enum, a size, a duration, a count, a log
/// scope, a target triple) starts with `-` or `@`.
fn buildOptionValuePlain(value: []const u8) bool {
    return value.len > 0 and value[0] != '-' and value[0] != '@';
}

/// True when a `-` token is a build option on the allow-list: a `-D` project
/// option, `-j<N>`, or a `build_allowed_flags` name with an optional `=value`.
fn buildFlagAllowed(arg: []const u8) bool {
    if (std.mem.startsWith(u8, arg, "-D")) return arg.len > 2;
    if (std.mem.startsWith(u8, arg, "-j")) return allDigits(arg[2..]);
    const name = if (std.mem.indexOfScalar(u8, arg, '=')) |eq| arg[0..eq] else arg;
    for (build_allowed_flags) |flag| {
        if (std.mem.eql(u8, name, flag)) return true;
    }
    return false;
}

/// True for a non-empty run of ASCII digits.
fn allDigits(text: []const u8) bool {
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return text.len > 0;
}

/// clang flags that take a path, glued (`-Iinclude`) or as the next token
/// (`-include config.h`). Allowed only with a workspace-relative operand.
const cflag_path_flags = [_][]const u8{
    "-include",
    "-imacros",
    "-isystem",
    "-idirafter",
    "-iquote",
    "-I",
};

/// clang flags without an operand that may follow `-cflags`.
const cflag_exact = [_][]const u8{
    "-w",
    "-pedantic",
    "-pedantic-errors",
    "-ansi",
    "-pthread",
    "-nostdinc",
    "-nostdinc++",
    "-nostdlibinc",
    "-nobuiltininc",
    "-undef",
    "-trigraphs",
    "-g",
    "-g0",
    "-g1",
    "-g2",
    "-g3",
    "-ggdb",
    "-ggdb0",
    "-ggdb1",
    "-ggdb2",
    "-ggdb3",
    "-glldb",
    "-gdwarf",
    "-gdwarf-2",
    "-gdwarf-3",
    "-gdwarf-4",
    "-gdwarf-5",
    "-gdwarf32",
    "-gdwarf64",
    "-gline-tables-only",
    "-gline-directives-only",
    "-gmlt",
    "-gfull",
    "-gused",
    "-gcolumn-info",
    "-gno-column-info",
    "-gstrict-dwarf",
    "-gno-strict-dwarf",
    "-gcodeview",
    "-gpubnames",
    "-gno-pubnames",
    "-ginline-line-tables",
    "-gno-inline-line-tables",
    "-gz",
    "-gz=none",
    "-gz=zlib",
    "-gz=zstd",
};

/// `-f<name>` / `-fno-<name>` switches without a value that may follow
/// `-cflags`. None of them reads or writes a file.
const cflag_f_switches = [_][]const u8{
    "PIC",
    "pic",
    "PIE",
    "pie",
    "plt",
    "omit-frame-pointer",
    "strict-aliasing",
    "strict-overflow",
    "strict-enums",
    "strict-return",
    "wrapv",
    "trapv",
    "exceptions",
    "rtti",
    "unwind-tables",
    "asynchronous-unwind-tables",
    "stack-protector",
    "stack-protector-all",
    "stack-protector-strong",
    "stack-clash-protection",
    "function-sections",
    "data-sections",
    "common",
    "builtin",
    "inline",
    "inline-functions",
    "signed-char",
    "unsigned-char",
    "short-enums",
    "short-wchar",
    "fast-math",
    "finite-math-only",
    "math-errno",
    "associative-math",
    "reciprocal-math",
    "unsafe-math-optimizations",
    "signed-zeros",
    "trapping-math",
    "rounding-math",
    "merge-all-constants",
    "delete-null-pointer-checks",
    "vectorize",
    "slp-vectorize",
    "tree-vectorize",
    "unroll-loops",
    "visibility-inlines-hidden",
    "ms-extensions",
    "gnu-keywords",
    "gnu89-inline",
    "blocks",
    "threadsafe-statics",
    "access-control",
    "char8_t",
    "coroutines",
    "sized-deallocation",
    "aligned-allocation",
    "declspec",
    "dollars-in-identifiers",
    "freestanding",
    "hosted",
    "lax-vector-conversions",
    "color-diagnostics",
    "diagnostics-show-option",
    "diagnostics-absolute-paths",
    "caret-diagnostics",
    "show-column",
    "show-source-location",
    "spell-checking",
    "elide-constructors",
    "standalone-debug",
    "limit-debug-info",
    "debug-macro",
    "sanitize-recover",
    "sanitize-trap",
    "sanitize-minimal-runtime",
    "jump-tables",
    "zero-initialized-in-bss",
    "semantic-interposition",
    "addrsig",
    "keep-inline-functions",
    "pack-struct",
    "permissive",
    "verbose-asm",
    "wrapv-pointer",
    "strict-vtable-pointers",
    "assume-sane-operator-new",
};

/// `-f<name>=<value>` options that may follow `-cflags`. The value is held to
/// `cflagValueSafe`, so it cannot be a path with a directory part.
const cflag_f_values = [_][]const u8{
    "sanitize",
    "no-sanitize",
    "sanitize-recover",
    "no-sanitize-recover",
    "sanitize-trap",
    "no-sanitize-trap",
    "sanitize-coverage",
    "visibility",
    "trivial-auto-var-init",
    "fp-contract",
    "fp-model",
    "fp-exception-behavior",
    "denormal-fp-math",
    "excess-precision",
    "complex-arithmetic",
    "diagnostics-color",
    "diagnostics-format",
    "error-limit",
    "macro-backtrace-limit",
    "template-depth",
    "template-backtrace-limit",
    "constexpr-depth",
    "constexpr-steps",
    "constexpr-backtrace-limit",
    "bracket-depth",
    "max-errors",
    "message-length",
    "pack-struct",
    "max-type-align",
    "tls-model",
    "strict-flex-arrays",
    "zero-call-used-regs",
    "cf-protection",
    "function-alignment",
    "align-functions",
    "align-loops",
    "inline-limit",
    "patchable-function-entry",
};

/// `-f<name>=<old>=<new>` options that rewrite path *strings* embedded in the
/// output (debug info, `__FILE__`, coverage mappings). They open no file, so
/// their value may contain path separators.
const cflag_f_prefix_maps = [_][]const u8{
    "debug-prefix-map",
    "macro-prefix-map",
    "file-prefix-map",
    "coverage-prefix-map",
};

/// `-m` spellings that are not plain target options: they take a further
/// token for another parser (`-mllvm <llvm option>`) or name files.
const cflag_m_denied_prefixes = [_][]const u8{
    "-mllvm",
    "-mmlir",
    "-module",
    "-multi",
    "-mlink",
    "-main-file-name",
};

/// Validates the clang token at `rest[0]` (a token between `-cflags` and its
/// `--`). Returns how many tokens it spans (1, or 2 when the flag takes its
/// operand as the next token), or null when the token is not on the
/// allow-list. Anything that could name a file outside the workspace is off
/// the list: bare operands, `@file`, `-o`, `-MF`/`-MD`, `-B`, `-specs`,
/// `--config`, `-Xclang`, `-ftime-trace=`, `-fprofile-*=`, `-fplugin=`,
/// `-isysroot`, `-ivfsoverlay`, `-Wp,`/`-Wa,`/`-Wl,`, and so on.
fn cflagTokens(rest: []const []const u8) ?usize {
    const arg = rest[0];
    if (arg.len < 2 or arg[0] != '-') return null;

    for (cflag_path_flags) |flag| {
        if (!std.mem.startsWith(u8, arg, flag)) continue;
        if (arg.len == flag.len) {
            if (rest.len < 2 or !cflagPathOperandSafe(rest[1])) return null;
            return 2;
        }
        return if (cflagPathOperandSafe(arg[flag.len..])) 1 else null;
    }
    for ([_][]const u8{ "-D", "-U" }) |flag| {
        if (!std.mem.startsWith(u8, arg, flag)) continue;
        if (arg.len > flag.len) return 1;
        if (rest.len < 2 or rest[1].len == 0 or rest[1][0] == '-' or rest[1][0] == '@') return null;
        return 2;
    }
    for (cflag_exact) |flag| {
        if (std.mem.eql(u8, arg, flag)) return 1;
    }
    if (std.mem.eql(u8, arg, "-x")) {
        if (rest.len < 2 or rest[1].len == 0 or !cflagValueSafe(rest[1])) return null;
        return 2;
    }
    if (arg[1] == 'x' or arg[1] == 'O') return if (cflagValueSafe(arg[2..])) 1 else null;
    if (arg[1] == 'W') {
        // `-Wp,<arg>`, `-Wa,<arg>`, and `-Wl,<arg>` forward to the preprocessor,
        // assembler, and linker; warning names never contain a comma.
        if (std.mem.indexOfScalar(u8, arg, ',') != null) return null;
        return if (cflagValueSafe(arg[2..])) 1 else null;
    }
    for ([_][]const u8{ "-std=", "--std=", "-stdlib=" }) |flag| {
        if (!std.mem.startsWith(u8, arg, flag)) continue;
        return if (arg.len > flag.len and cflagValueSafe(arg[flag.len..])) 1 else null;
    }
    if (arg[1] == 'm') {
        for (cflag_m_denied_prefixes) |prefix| {
            if (std.mem.startsWith(u8, arg, prefix)) return null;
        }
        return if (arg.len > 2 and cflagValueSafe(arg[2..])) 1 else null;
    }
    if (arg[1] == 'f') return if (cflagFOptionAllowed(arg[2..])) 1 else null;
    return null;
}

/// True for an `-f` option body (`PIC`, `no-rtti`, `sanitize=undefined`) on
/// one of the vetted lists.
fn cflagFOptionAllowed(body: []const u8) bool {
    if (std.mem.indexOfScalar(u8, body, '=')) |eq| {
        const name = body[0..eq];
        const value = body[eq + 1 ..];
        if (value.len == 0 or value[0] == '@') return false;
        for (cflag_f_prefix_maps) |allowed| {
            if (std.mem.eql(u8, name, allowed)) return true;
        }
        if (!cflagValueSafe(value)) return false;
        for (cflag_f_values) |allowed| {
            if (std.mem.eql(u8, name, allowed)) return true;
        }
        return false;
    }
    const name = if (std.mem.startsWith(u8, body, "no-")) body[3..] else body;
    for (cflag_f_switches) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

/// True when a clang option value is made of characters that cannot form a
/// path with a directory part (no `/`, `\`, or whitespace) and cannot start a
/// response file.
fn cflagValueSafe(value: []const u8) bool {
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        switch (byte) {
            '-', '_', '.', '+', '=', ',', ':' => {},
            else => return false,
        }
    }
    return true;
}

/// True for a workspace-relative include operand: non-empty, not another flag
/// or response file, not absolute, and without `..` components.
fn cflagPathOperandSafe(operand: []const u8) bool {
    if (operand.len == 0) return false;
    if (operand[0] == '-' or operand[0] == '@' or operand[0] == '=') return false;
    return !pathEscapes(operand);
}

/// Picks the parse mode for one of the run keywords zigars accepts
/// (`build`, `build-test`, `test`, `check`, `fmt-check`). `test` without a
/// file runs `zig build test`. Returns null for unknown keywords so the caller
/// reports its own invalid-command error.
pub fn modeForKeyword(keyword: []const u8, has_file: bool) ?Mode {
    if (std.mem.eql(u8, keyword, "build") or std.mem.eql(u8, keyword, "build-test")) return .build;
    if (std.mem.eql(u8, keyword, "test")) return if (has_file) .compiler else .build;
    if (std.mem.eql(u8, keyword, "check") or std.mem.eql(u8, keyword, "fmt-check")) return .compiler;
    return null;
}

/// Picks the parse mode from a planned argv (`zig <subcommand> ...`).
/// `zig build ...` uses build mode; every other subcommand is a compiler
/// command.
pub fn modeForArgv(argv: []const []const u8) Mode {
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "build")) return .build;
    return .compiler;
}

/// True when a token is a path operand that escapes the workspace: an
/// absolute path, or any `..` component. Glued/inline operands of path flags
/// are unwrapped first. Bare tokens are treated as operands, so a value such as
/// `-target x86_64-linux` passes while `/etc/passwd` or `../x.zig` does not.
pub fn namesOutsidePath(arg: []const u8) bool {
    if (arg.len == 0) return false;
    if (arg[0] != '-') return pathEscapes(arg);
    for (glued_path_flags) |flag| {
        if (!std.mem.startsWith(u8, arg, flag) or arg.len == flag.len) continue;
        var operand = arg[flag.len..];
        if (operand[0] == '=') {
            operand = operand[1..];
        } else if (std.mem.startsWith(u8, flag, "--")) {
            // `--script-foo` is a different long flag, not a glued operand.
            continue;
        }
        if (pathEscapes(operand)) return true;
    }
    return false;
}

/// True for absolute paths (POSIX or Windows spelling, on every host) and for
/// paths with a `..` component.
fn pathEscapes(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.fs.path.isAbsolutePosix(path) or std.fs.path.isAbsoluteWindows(path)) return true;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return true;
    }
    return false;
}

/// Returns the first rule that rejects `arg` in `mode`.
fn deniedRule(mode: Mode, arg: []const u8) ?Rule {
    for (rules) |rule| {
        if (!rule.modes.has(mode)) continue;
        if (matches(rule, arg)) return rule;
    }
    return null;
}

/// Applies one rule's match kind to a token.
fn matches(rule: Rule, arg: []const u8) bool {
    return switch (rule.match) {
        .prefix => std.mem.startsWith(u8, arg, rule.flag),
        .exact => std.mem.eql(u8, arg, rule.flag),
        .exact_or_inline => std.mem.eql(u8, arg, rule.flag) or hasInlineValue(arg, rule.flag),
        .inline_only => hasInlineValue(arg, rule.flag),
    };
}

/// True for `<flag>=<anything>`.
fn hasInlineValue(arg: []const u8, flag: []const u8) bool {
    return arg.len > flag.len and std.mem.startsWith(u8, arg, flag) and arg[flag.len] == '=';
}
