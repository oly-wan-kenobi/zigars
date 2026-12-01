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
//!   (absolute operands or `..` components).
//!
//! Those are rejected. Everything else (`-D` options, `-O`, `-target`,
//! `--summary`, step names, `-I include`, ...) passes through verbatim. This
//! module is pure: callers map a Rejection onto their own error shape.
const std = @import("std");

/// How zig parses the forwarded tokens.
pub const Mode = enum {
    /// `zig build [steps] [args]` (including `zig build test`). The build
    /// runner treats everything after a standalone `--` as arguments for run
    /// steps, so checking stops there.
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
            .dependency_override => "zig arguments that resolve dependencies from build.zig.zon (no --fork)",
            .test_executor => "zig arguments that run tests with the default runner (no --test-runner, --test-cmd, or --test-cmd-bin)",
            .compiler_server => "zig arguments without the compiler server protocol (no --listen)",
            .network_listener => "zig build arguments that do not start the build web interface (no --webui, --webui=<ip>, --fuzz without a limit, or --time-report)",
            .module_source => "zig arguments without -M module roots",
            .system_root => "zig arguments that keep the host system integration (no --sysroot, --libc, --search-prefix, --system, --libc-runtimes, or --dynamic-linker)",
            .outside_path_operand => "workspace-relative path operands without '..' components",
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
            .dependency_override => "Drop --fork; declare local overrides as path dependencies inside the workspace build.zig.zon.",
            .test_executor => "Drop the flag; configure custom test runners or emulators in build.zig and run them with zig_test without a file.",
            .compiler_server => "Drop --listen; zigars captures compiler and build output itself.",
            .network_listener => "Drop the flag. --webui starts an HTTP server (on any address given with --webui=<ip>), and --fuzz without a limit and --time-report both imply it. For bounded fuzzing pass --fuzz=<limit>, for example --fuzz=10K.",
            .module_source => "Drop -M; declare modules in build.zig and run zig_test without a file.",
            .system_root => "Drop the flag; configure system integration in build.zig or start zigars in an environment that already provides it.",
            .outside_path_operand => "Pass workspace-relative paths without '..' components; forwarded zig arguments may not name files outside the workspace.",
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

/// Every denied flag, checked in order. Spellings come from `zig build -h` and
/// `zig test -h` for Zig 0.16 and 0.17 (0.17 renamed `--zig-lib-dir` to
/// `--zig-lib=`, added `--fork <path>`, and gave `zig build` a `--listen=-`
/// build server; both spellings are listed). The other 0.17 build options
/// (`--print-configuration`, `--print-configuration-path`, `--cache-poison`)
/// only print or tune configuration caching, so they pass through. The build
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
    for (args) |arg| {
        // The build runner hands everything after `--` to run steps.
        if (mode == .build and std.mem.eql(u8, arg, "--")) return null;
        if (deniedRule(mode, arg)) |rule| return .{ .arg = arg, .flag = rule.flag, .reason = rule.reason, .mode = mode };
        if (mode == .compiler and namesOutsidePath(arg)) {
            return .{ .arg = arg, .flag = "path operand", .reason = .outside_path_operand, .mode = mode };
        }
    }
    return null;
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
