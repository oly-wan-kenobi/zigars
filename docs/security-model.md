# Security Model

zigars is a deterministic development workbench, not an operating-system
sandbox.

The primary boundary is the configured workspace:

- The server refuses to start when the workspace (`--workspace`, or the
  current directory when it is omitted) is a filesystem root (`/`, `C:\`, a
  UNC share root), the user's home directory (`HOME`, or `USERPROFILE` on
  Windows, realpathed), or a directory that contains it such as `/home` or
  `C:\Users`. Every file under the root is inside the sandbox, so such a
  workspace would expose SSH keys, credentials, shell history, and dotfiles.
  `--allow-broad-workspace` turns the home-directory refusal into a stderr
  warning; filesystem roots are refused even then. The check runs in server
  mode; the read-only `zigars cli` reports are not gated. When `HOME` is
  unset, empty, relative, or names a directory that does not exist (some GUI
  launchers and service managers start processes that way), the home
  directory is taken from the current user's `/etc/passwd` entry instead; if
  that gives nothing either, the server says on stderr that the
  home-directory check was skipped.
- The workspace must be an existing directory. A regular file or a missing
  path stops the server (and `zigars cli`) with a one-line message and exit
  code 3.
- Executable paths given at startup (`--zig-path`, `--zls-path`,
  `--zlint-path`, `--zwanzig-path`, `--zflame-path`, `--diff-folded-path`,
  `--backend-path`, `--extra-zig-path`) that are relative and contain a
  directory part, such as `./tools/zig`, are resolved once against the
  directory zigars was started in. Commands run with the workspace as their
  working directory, so resolving such a path there would let a file inside
  the workspace stand in for the configured tool. Bare names such as `zig`
  (the default for every backend) are looked up on the startup `PATH` when a
  command runs, but only in its absolute entries: an empty or relative entry
  (`bin`, `.`, `node_modules/.bin`) would name a directory inside the
  workspace, so it is skipped, and a tool found only there is reported as not
  found. On POSIX the `PATH` handed to children keeps only its absolute
  entries for the same reason (it is left out when none remain), so a child
  such as ZLS that looks up `zig` itself does not find a workspace copy
  either; `--inherit-env` passes the server's `PATH` unchanged to
  zigars-managed commands.
- User-provided paths must resolve under `--workspace`.
- Existing input paths, existing output paths, and the nearest existing output
  parent are realpathed. Symlinks are supported only when the real target stays
  inside the workspace; symlink escapes are rejected even when the final output
  directory does not exist yet. A symlink that cannot be resolved (dangling or
  looping) is refused wherever it appears in an input or output path, so a
  backend is never handed a name that would create the link's target. Paths
  that hold a NUL byte are refused too. All of these return
  `path_outside_workspace`. A path of 4096 bytes or more, as given or once
  joined to the workspace root, returns `path_too_long`, and so does a name
  longer than the file system allows (usually 255 bytes).
- Reads open without blocking and accept regular files only: a FIFO, socket,
  or device node inside the workspace fails the call at once instead of
  hanging it.
- Reads, existence checks, directory scans, deletes, and writes then open the
  canonical path through its parent directory handle: the final component is
  opened without following symlinks, and on Linux and macOS the parent
  handle's own path is checked against the workspace. A file or directory
  swapped for an outside-pointing symlink after the check is refused, not
  followed. Writes create a temporary file in that parent and rename it into
  place, so a final-component symlink is replaced, never written through. A
  delete removes the entry at the name: a symlink there is removed itself,
  never its target. The artifact registry reads artifacts the same way.
- The artifact registry file (`.zigars-cache/artifacts/registry.jsonl`) is
  never followed: a symlink, FIFO, or other non-regular file at its name
  fails the call that records an artifact, a registry directory that resolves
  to source or into `.git/` returns `protected_source_path`, and the rewrite
  replaces the entry rather than writing through it.
- On Windows, paths below the workspace may not contain `:` (NTFS alternate
  data streams), reserved device names (`CON`, `PRN`, `AUX`, `NUL`,
  `COM1`-`COM9`, `LPT1`-`LPT9`, with or without an extension), or a name that
  ends in a dot or a space, which Windows strips (`src\new.zig.` would create
  `src\new.zig`); such paths return `unsafe_windows_path`. Containment
  compares case-insensitively there.
- The artifact-root rule below reads a path with the host's separators: on
  Linux and macOS `\` is part of a file name, so `zig-out\flame.svg` is a file
  at the workspace root, not one under `zig-out/`.
- Source writes require `apply=true`.
- Patch-session writes additionally require matching preimage hashes from the
  preview. An apply archives its preimages and appends its history record under
  `.zigars-cache/patch-sessions/` before the first source write, and restores
  the files it already wrote if a later write fails. A cancellation is
  honoured only before the first source write; after that the writes, any
  rollback, and the history marker closing a rolled-back apply complete even
  if the call is cancelled, so a cancelled apply never stops with only some
  files written. Refactor tools follow the same rule. Session ids are a single
  path component (letters, digits, `.`, `_`, `-`; no `..`); each id archives
  into its own directory (lower-cased id plus a hash of the exact id), and
  preimage archives are created with mode 0600. Source writes keep the
  replaced file's permission bits.
- Rollback acts only on session records the server wrote to its own history
  file; the revert tool takes no caller-supplied history. Every recorded file
  is re-checked before anything is written: its path must still be canonical
  and editable under the edit policy, its current hash must still match the
  applied output, and its preimage is read only from the session's own archive
  directory and must match the recorded size and SHA-256. A file is deleted
  only when the record shows the session created it.
- Edit policy is decided on the canonical workspace-relative path after
  sandbox resolution, so `./`, `..`, and symlink spellings classify as the
  file they reach. Generated, cache, artifact, and vendored paths are
  classified separately and should be changed through source inputs or
  regeneration commands. Version-control metadata (`.git/`, `.hg/`, `.svn/`,
  `.jj/`, and similar, at any depth) is never editable through an editing
  tool.
- Refactor tools (`zig_organize_imports`, `zig_update_imports`,
  `zig_move_decl`, `zig_extract_decl`) and `zig_format` parse their rewritten
  Zig or ZON output and refuse to write a result with parse errors its input
  did not have.
- Artifact writes never touch source. Zig, ZON, and C-family source files
  (`.zig`, `.zon`, `.c`, `.h`, `.cpp`, `.m`, `.s`, and similar) outside
  `.zigars-cache/` and `zig-out/`, and anything under `.git/`, are written only
  by apply-gated source tools (patch sessions, formatter and patch-preview
  apply, revert). The workspace store refuses every other write to such a path
  with `protected_source_path`, checked on the canonical target, so a symlink or
  `..` that lands on `src/main.zig` is refused too. This covers baselines,
  reports, generated configs, SBOMs, and every other artifact writer, with or
  without `apply=true`. Tools whose backend writes the output itself
  (`zig_tracy_capture`, `zig_samply_record`, `zig_heaptrack_run`,
  `zig_callgrind_report`, `zig_afl_run`) get the same refusal when the output
  path is resolved, before the backend runs.
- `zig_flamegraph`, `zig_flamegraph_diff`, and `zig_analysis_graphs` write
  without `apply=true` only under `.zigars-cache/` or `zig-out/`. The flamegraph
  tools also need the expected extension (`.svg`, and `.folded` for the diff
  intermediate); `zig_analysis_graphs` writes into an output directory, so only
  its location is checked. Any other output returns
  `artifact_output_requires_apply` before a backend runs. Tools that write to a
  caller-chosen `output` path carry `overwrites_files` risk metadata and
  advertise `destructiveHint=true`.
- stdout is reserved for MCP JSON-RPC; logs go to stderr.
- Audit JSONL is off by default. When enabled with `--audit-log`, metadata mode
  records payload hashes and sizes, redacted mode masks secret-like JSON fields
  (also inside JSON carried in a string, such as a tool result's text
  fallback), and full mode records raw MCP payloads only with explicit
  `--audit-log-mode full` plus a stderr privacy warning. `--audit-log-mode`
  without `--audit-log` stops the server at startup, so a mode that would
  record nothing is not accepted silently. The audit path is
  resolved like any artifact output: it may not be protected source or lie
  under `.git/`, and a symlink that is dangling or leaves the workspace is
  refused. The server does not start unless the resolved path is a regular
  file or can be created as one. Its directory is opened, and created when
  missing, from a handle on the workspace root one component at a time
  without following a symlink, and the log is opened relative to that handle
  with the final component not followed either, so a directory swapped for a
  symlink after the check cannot move the log. Records are appended with
  `O_APPEND` on POSIX.
- Tool arguments are validated against typed metadata before handlers run.
- Free-form `args` are split into argv vectors and are not passed through a
  shell.
- Suggested commands in results (`command`, `commands`, `rerun_command`,
  `next_command`, `verification_command`, profiler and flash commands, and
  similar fields) are never run by zigars, but people and agents paste them
  into a shell. Every file path, step name, test filter, target, and other
  caller- or checkout-derived word in them is written as one POSIX shell word
  (`src/domain/shell_words.zig`): plain words are unchanged, anything else is
  single-quoted, so a file named `x$(touch pwned).zig` stays a file name. A
  path that starts with `-` gets a `./` prefix so it is not read as a flag,
  and a `zig build` step whose name starts with `-` gets no command, because
  the build runner would read it as an option.
- Forwarded `args` cannot carry Zig flags that move work outside the
  workspace. One policy (`src/domain/zig/build_flags.zig`) covers every tool
  that forwards `args` to `zig`: `zig_build`, `zig_test`,
  `zig_explain_errors`, `zig_compile_error_index`, `zig_translate_c`,
  `zig_junit`, `zig_matrix_check`, `zig_test_failure_triage`,
  `zigars_failure_fusion`, `zig_build_events`, `zig_test_events`, and
  `zigars_job_start`. A rejected token returns an
  `argument_error` on the `args` field that names the token (`actual`), the
  denied flag, the policy reason, and the zig parse mode, and nothing runs.
  `zig_tool_plan` reports the same verdict under `args_policy`. A token that
  starts with `@` is refused in every position and for every command, because
  `zig` and clang read it as a response file and expand more arguments from it
  after the check has run. Rejected, in every operand form (`--flag value`,
  `--flag=value`, glued):
  - install output: `--prefix`, `-p`, `--prefix-lib-dir`, `--prefix-exe-dir`,
    `--prefix-include-dir`;
  - emitted files: `-femit-*`, `--verbose-llvm-ir=<file>`,
    `--verbose-llvm-bc=<file>`;
  - caches and toolchain: `--cache-dir`, `--global-cache-dir`,
    `--zig-lib-dir`, `--zig-lib` (Zig 0.17);
  - replaced build or test logic: `--build-file`, `--build-runner`, `--fork`,
    `--pkg-dir` (Zig 0.17: the directory dependencies are read from),
    `--listen` (the compiler server, and the Zig 0.17 `zig build --listen=-`
    build server), and for direct compiler commands `--test-runner`,
    `--test-cmd`, `--test-cmd-bin`, and `-M` module roots;
  - system roots: `--sysroot`, `--libc`, `--search-prefix`, `--system`,
    `--libc-runtimes`/`--glibc-runtimes`, and `--dynamic-linker`;
  - network listeners (`zig build` only): `--webui` and `--webui=<ip>`,
    which start the build web interface as an HTTP server on loopback or on
    any address given (for example `0.0.0.0`), plus a bare `--fuzz` and
    `--time-report`, which imply `--webui` and keep the build runner
    serving until the tool timeout. `--fuzz=<limit>` (for example
    `--fuzz=10K`) does not start the web interface and passes through. This
    keeps forwarded arguments from opening a listener that the loopback-only
    HTTP transport policy would refuse.

  For `zig build` the list above is only the part with a specific reason: the
  build runner has a small, closed option set, so the policy is an allow-list.
  A token that starts with `-` passes only if it is a `-D<name>[=value]`
  project option, `-j<N>`, or one of the build options that cannot name a
  path or replace what runs (`--summary`, `--release`, `--verbose`, `--color`,
  `--error-style`, `--seed`, `--fuzz=<limit>`, `--maxrss`, `--test-timeout`,
  `--fetch`, `--watch`, `-fsys=<name>`, `-freference-trace`, `-fincremental`,
  the `-fqemu`/`-fwine`-style runner switches, the `--verbose-*` and
  `--debug-*` diagnostics, and the like). Anything else is refused as
  `unsupported_build_flag`, so a path-taking option added by a later Zig
  release is denied until it has been reviewed. Step names pass through. An
  allowed option that takes the next token as its value (`--summary all`,
  `--color off`, `--maxrss <size>`, `--test-timeout <time>`,
  `--error-limit <n>`, `--debug-log <scope>`, `--debug-target <triple>`, and
  the like) consumes that token, which must be a plain value: the build
  runner reads the next token as the value whatever it is, so a value that
  is `--`, another option, or an `@file`, or a missing value, is refused as
  `build_option_value`. Checking stops at a standalone `--` only where an
  option could stand, because the build runner hands everything after it to
  the programs run steps start and parses none of it itself.

  Direct compiler commands (`zig test <file>`, `zig ast-check`,
  `zig fmt --check`, `zig translate-c`) accept far more flags, so they keep
  the deny-list and also reject path operands that are absolute or contain
  `..`, including the operands of `-I`, `-isystem`, `-L`, `-l`, `-rpath`,
  `-T`, `--embed-dir`, and similar flags; workspace-relative operands such as
  `-I include` still pass, and options such as `-O`, `-target`, and `-D...`
  are forwarded unchanged. Tokens between `-cflags` and its closing `--` go
  to clang verbatim, so each one must be on a vetted list of clang flags that
  cannot name a file: `-D`/`-U` macros, `-W` warnings, `-O` levels, `-std=`,
  `-g` debug-info switches, `-m` machine options, and a fixed set of `-f`
  switches (for example `-fno-sanitize=undefined`, `-fPIC`,
  `-fvisibility=hidden`), plus `-I`, `-isystem`, `-iquote`, `-idirafter`,
  `-include`, and `-imacros` with a workspace-relative operand. Everything
  else there is refused as `cflags_passthrough`, including `-o`, `-MF`,
  `-Xclang`, `-fplugin=`, `--sysroot`, and `@file`. `-rcflags` (the resource
  compiler's passthrough) is refused outright.
- File operands that zigars passes to `zig` are always the resolved absolute
  workspace path, never the caller's raw string, so a `file` such as
  `-femit-bin=/x` cannot be parsed as a flag. `zig_zon_dep_sync` accepts only
  `https://`, `http://`, and `git+https://` URLs, so a `url` that starts with
  `-`, names a bare host path, or uses `file://` is refused. The check covers
  the URL declared in build.zig.zon as well as a `url` override. `zig fetch`
  reads a `file://` path from anywhere on the host and extracts it into the
  workspace, which would bypass the workspace read sandbox; a local package
  belongs in build.zig.zon as a `.path` dependency.
- `zig_zon_dep_sync` runs `zig fetch` only with `apply=true`, because the fetch
  makes a network request and writes the global package cache. A preview runs
  nothing and returns the planned argv in `planned_fetch_command`.
- zigars runs only executables chosen when the server starts. Zig, ZLS, ZLint,
  zwanzig, zflame, and diff-folded come from their path flags; every other
  backend a tool runs per call (ZVM, Samply, Tracy, LLDB, heaptrack, Valgrind,
  AFL++, llvm-objdump, llvm-dwarfdump, llvm-symbolizer, QEMU, and the flash
  tools) comes from the repeatable `--backend-path <name>=<path>` flag, or runs
  by name from the startup `PATH` when unset. Per-call path arguments such as
  `zvm_path`, `lldb_path`, or `qemu_path` are accepted only when they equal the
  configured path; anything else returns an `argument_error` naming the
  configured path and the flag that changes it, and nothing runs.
  `zig_matrix_check` runs only `--zig-path` and the repeatable
  `--extra-zig-path` toolchains, and `zig_flash_plan`'s `flash_tool` must name
  `probe-rs`, `openocd`, `pyocd`, or `picotool` (or a configured path of one).
  Unknown backend names stop the server at startup. See
  [backends.md](backends.md#per-call-backends).
- Tools that run any backend (`executes_backend` in their risk metadata) are
  never advertised with the MCP `readOnlyHint`, even when they change nothing,
  so clients do not auto-approve process execution. Such tools can still report
  `idempotentHint`. ZLS read requests (`zig_hover`, `zig_definition`,
  `zig_references`, `zig_completion`, `zig_signature_help`,
  `zig_document_symbols`, `zig_workspace_symbols`, `zig_diagnostics`, and the
  preview-only `zig_rename`, `zig_code_actions`, and `zig_code_action_preview`)
  are the exception: they query the long-lived ZLS session zigars manages, and
  their document sync only refreshes that session's memory, so they are
  advertised as read-only and non-destructive. When ZLS cannot answer,
  `zig_diagnostics` instead runs `zig ast-check` on the saved file. That uses
  the Zig binary configured at startup with a fixed argv and a
  sandbox-resolved path, and it runs no project code and writes nothing.
- `openWorldHint` comes from the `open_world` risk flag, which every tool that
  runs project code or a caller command must set (the build script or command
  can reach the network), and which `zig_zon_dep_sync` sets for its
  apply-gated `zig fetch`. Session-state tools (`zigars_resource_subscribe`,
  `zigars_resource_unsubscribe`, `zigars_job_cancel`, `zigars_roots_sync`,
  `zigars_workspace_select`) carry `mutates_session_state`: they are not
  read-only, but they are not destructive either. `idempotentHint` is declared
  per tool for every tool with a side effect: an apply-gated formatter or an
  artifact export is idempotent, while `zigars_job_start`,
  `zigars_decision_record`, `zigars_resource_subscribe`, `zig_extract_decl`,
  and tools that run project or caller code are not.
- Parser-backed tools run the configured `zig` for two read-only commands only:
  `zig version` (cached per zig path, PATH, and executable identity) and, when
  the project's Zig release differs from zigars' parser release,
  `zig ast-check <file>` on the absolute path of a workspace file that already
  resolved inside the sandbox, with a 10 s cap per file and at most six files
  per call. Neither command runs `build.zig`, tests, or project code. Resource
  reads and snippet checks never spawn either command.
- Tools whose plan is `pure_analysis` start no process, and no tool with that
  plan may carry an `executes_*` risk flag; a test calls every such tool and
  fails when one spawns. The offline docs tools (`zig_builtin_list`,
  `zig_builtin_doc`, `zig_std_search`, `zig_std_item`, `zig_lang_ref_search`)
  are among them: they read the toolchain's `lib_dir`, `std_dir`, and `version`
  from a `zig env` snapshot the server takes once at startup (5 s cap, keyed
  like the `zig version` cache). When the configured Zig executable changes
  during a session, the snapshot is taken again after the next command a
  command-running tool starts. Until then the builtin tools use the bundled
  catalog, and the stdlib and language-reference tools return an error that
  says the snapshot is missing instead of running `zig env` themselves.
- `zig_semantic_refs` and `zig_semantic_callers` run the configured ZLint as
  `zlint --print-ast <file>` on scanned workspace files to confirm matches.
  They declare `executes_backend`, so they are advertised without
  `readOnlyHint` and `zigars_tool_call` refuses them.
- `zig_build_graph`, `zig_build_targets`, and `zig_build_options` run
  `zig version` and, when it reports Zig 0.17 or newer, exactly
  `zig build --print-configuration` in the workspace root, with no caller
  arguments, the managed allowlisted environment, the tool timeout, and capped
  output (16 MiB of configuration, 1 MiB of stderr). That command executes the
  project's `build.zig`, can fetch missing build.zig.zon dependencies, and
  writes the project's `.zig-cache`, so these tools declare
  `executes_project_code`: they are advertised with `destructiveHint` and
  without `readOnlyHint`, and default to the long-running timeout.
  `source: "heuristic"` scans build.zig text only and runs nothing; Zig 0.16
  projects always get the text scan.
- argv is handed to the operating system verbatim. zigars never reads a
  script's `#!` line to choose an interpreter, so a configured backend or tool
  path must be a file the OS itself will execute (on POSIX: it must have an
  execute bit).
- Command timeouts are total wall-clock deadlines, not per-read idle timers.
  Quick tools default to `--timeout-ms` (30000 ms unless configured).
  Long-running tools default to 300000 ms, or to `--timeout-ms` when that is
  larger. These are the tools that compile, fetch, or run project code:
  `zig_build`, `zig_test`, `zig_translate_c`, compile-error and validation runs,
  dependency fetches, and every tool whose risk metadata says it executes
  project code. Their `timeout_ms` schema shows `"default": 300000`. A
  per-call `timeout_ms` overrides either default. Every `timeout_ms` schema
  declares `"maximum": 3600000` (1 hour), and larger values are rejected.
- Spawned commands do not inherit the server's full environment. Each child
  (Zig, ZLS, optional backends, project build/test/run commands, profilers)
  receives only an allowlist defined in `src/domain/process_env.zig`: `PATH`,
  `HOME`, `USER`, `LOGNAME`, `LANG`, `LC_*`, `TZ`, `TERM`, `TMPDIR`/`TMP`/`TEMP`,
  `XDG_CACHE_HOME`, `XDG_CONFIG_HOME`, `ZIG_*` (for example
  `ZIG_GLOBAL_CACHE_DIR`, `ZIG_LOCAL_CACHE_DIR`, `ZIG_LIB_DIR`), `TRACEPARENT`,
  `TRACESTATE`, and on Windows `SystemRoot`, `ComSpec`, `PATHEXT`,
  `USERPROFILE`, `APPDATA`, `LOCALAPPDATA`, `ProgramData`, and `WINDIR` (names
  match case-insensitively on Windows). Everything else, such as API tokens,
  cloud credentials, SSH agent sockets, and proxy settings, is dropped. The
  operator opt-in `--inherit-env` restores full inheritance for
  zigars-managed commands, for example when `zig fetch` needs `HTTPS_PROXY` or
  a version manager needs its own variables. Agent-chosen commands always use
  the allowlist, even under `--inherit-env`: the free-form `command` of
  `zig_profile_run`, `zig_bench_run`, `zig_coverage_run`, `zig_libfuzzer_run`,
  and `zig_samply_record`, and a caller-named workspace binary executed under a
  debugger, emulator, or memory tool (`zig_lldb_backtrace`, `zig_core_inspect`,
  `zig_valgrind_memcheck`, `zig_callgrind_report`, `zig_heaptrack_run`,
  `zig_afl_run`, `zig_qemu_test`). The
  trust manifest reports the active policy under `child_environment`. When an
  MCP request carries a valid W3C `traceparent` in `params._meta`, the commands
  its tool call spawns get that trace instead of an inherited one:
  `TRACEPARENT` names the request's span, and `TRACESTATE` is the request's
  `tracestate` (removed when it sent none, or when it is over 512 bytes). No
  other request value reaches a child environment; `_meta.baggage` is
  validated but never passed on.
- A command that times out, is cancelled, or exceeds its output limit is
  stopped together with everything it started. On POSIX each command leads its
  own process group; zigars sends the group SIGTERM, waits up to 2 seconds for
  the command to exit, then sends the group SIGKILL and reaps the command. On
  Windows each command runs in a Job Object with kill-on-close, which is
  terminated on timeout or cancellation and closed when the command finishes,
  so descendants still running at that point also end. Limitation: a POSIX
  descendant that moves itself into another process group or session (for
  example with `setsid` or a daemonizing double fork) is no longer in the
  command's group and is not signalled. If the Windows job cannot be created,
  only the direct child is terminated.
- A server that is told to stop takes its children with it. On POSIX, SIGTERM,
  SIGINT, or SIGHUP (stdio and HTTP transport alike; a signal the server was
  started ignoring stays ignored) makes zigars send SIGTERM to the process
  group of every running command and of ZLS, wait up to 2 seconds for the
  commands to exit, send SIGKILL to whatever is left, remove its HTTP token
  file, and then end from that same signal, so the exit status is the usual
  128 + signal number. A second signal skips the rest of the wait. On Windows
  the Job Objects end the children with the server. A server that is killed
  with SIGKILL or crashes cannot do any of this, and the same limitation as
  above applies to descendants that left their process group. Linux's
  parent-death signal (`PR_SET_PDEATHSIG`) does not close this gap: Zig 0.17's
  spawn has no hook between fork and exec to set it, and it fires when the
  spawning thread exits, which in zigars is a short-lived helper thread. A
  separate watchdog process that kills recorded groups when the server's pipe
  closes would race process-group id reuse, so zigars does not run one.
- ZLS runs in its own process group like any other command. A ZLS that does
  not answer `initialize` within `--zls-timeout-ms` is terminated and the call
  returns; at shutdown or restart zigars sends `shutdown` and `exit` with a
  bounded wait, gives ZLS up to 1 second to exit, and then terminates its
  process group, also when ZLS itself has already exited, so processes it
  started do not outlive it. Writes to ZLS's stdin are bounded by the same
  timeouts (on POSIX; Windows writes block), so a ZLS that stops reading
  cannot hold a tool call, the runtime lock, or server shutdown; such a
  session is ended and replaced on the next ZLS call.
- ZLS document sync reads files through the same sandbox: contained,
  without following a final symlink, without blocking, and regular files
  only.

Command-backed tools run with the user's privileges. Running `zig build`,
`zig test`, profilers, or project build scripts can execute local code.

Optional backends such as ZLS, ZLint, zwanzig, zflame, Samply, Tracy, and
platform profilers are local processes. Configure their paths explicitly when
using zigars in sensitive workspaces; a tool call cannot substitute another
executable. ZLint automatic fixes are delegated to the
configured binary and still require zigars' `apply=true` source-write gate.

HTTP transport is always local-only. `--transport http` must bind a loopback
host such as `127.0.0.1`, `localhost`, or `::1`; a non-loopback host stops the
server at startup (`UnsafeHttpHost`), and no flag exposes it as a remote
endpoint. The host is normalized once at startup, lower-cased and without
URL brackets, so `LOCALHOST` and `[::1]` bind the same way as `localhost` and
`::1`. Its supported use is local integration; stdio is the default
transport for agent clients.

Every HTTP request must carry the server's per-launch bearer token, so other
local processes and other users on the machine cannot drive tools (including
`apply=true` writes) just because they can reach the loopback port:

- At startup zigars generates the token: 32 bytes from the operating system's
  secure random source, written as 64 lowercase hex characters. Once the port
  is bound it writes the token to `<cache-dir>/http-<port>.token` (by default
  `<workspace>/.zigars-cache/http-8080.token`) with mode 0600. An existing
  entry at that name is removed first and the file is created exclusively, so
  a planted symlink is never followed. On Windows the file inherits the cache
  directory's access control list. A server that cannot bind its port never
  touches another server's token file.
- stderr names the token file; the token itself is never printed and never
  reaches stdout. A `shutdown` request, Ctrl-C (SIGINT), SIGTERM, or SIGHUP
  removes the file (on Windows, Ctrl-C, Ctrl-Break, or closing the console),
  but only while it still holds that run's token; zigars first stops its child
  processes (see above), then lets the signal end the process as before, and a
  signal the server was started ignoring stays ignored. A killed or crashed server leaves the file behind;
  the next start on that port replaces it. A `--http-token-file` is never
  removed.
- Clients send `Authorization: Bearer <token>` on every request, including
  DELETE and requests inside an open session. A request without it, with
  another scheme, with a wrong token, or with two `Authorization` headers gets
  401 with `WWW-Authenticate: Bearer realm="zigars"` (plus
  `error="invalid_token"` when a bearer token was sent) and a JSON-RPC error
  body. The check runs before the method, media-type, and body checks.
- The server keeps only the token's SHA-256 digest. A presented token is
  hashed and the two digests are compared in constant time.
- `--http-token-file <path>` supplies the token instead, for clients that need
  a stable value. The file must hold one token of 32-512 characters from the
  RFC 6750 `b64token` alphabet (letters, digits, `-._~+/`, trailing `=`);
  surrounding whitespace is ignored. zigars warns when other users can read or
  write the file, and does not write or remove it.
- `--http-no-auth` turns the check off, with a stderr warning. Use it only for
  local testing, for example with tools that cannot send headers.

The token is a local secret sent in clear text over loopback. It is not
network authentication, which is why non-loopback binds stay refused. It does
not separate processes running as the same user: they can read the token file
like any other file in the workspace.

Because any local web page can make the browser send requests to a loopback
port, the HTTP endpoint applies these checks to every method, including the
GET that opens a session's SSE stream, before it reads a request body:

- Exactly one `Host` header must be present, and it must name a loopback host
  (`localhost`, `127.0.0.1`, or `[::1]`), optionally followed by `:` and a
  decimal port, with nothing after it. A missing or repeated `Host`, and a
  value such as `localhost:evil.example`, get 403. This defeats DNS rebinding.
- A present `Origin` must be the server's own origin: `http`, a loopback host,
  and the bound port. Pages served from another local port, such as a dev
  server, are rejected with 403. Host and Origin are checked before the token.
- POST requires `Content-Type: application/json`. This rejects the CORS-simple
  `text/plain` and form posts that a page could send without a preflight.

zigars sends no CORS headers, so a browser blocks preflighted cross-origin
requests.

`Mcp-Session-Id` values are 128-bit random hex strings that scope the MCP
lifecycle (handshake, client capabilities, log level) per client. They are not
credentials: the bearer token is, and any client that has it can open a
session. They do scope what a client can reach: a `notifications/cancelled`
cancels only its own session's calls, an answer to an `elicitation/create`
completes the wait only when it comes from the session that was asked, and a
session's GET stream carries only that session's resource updates and log
lines. Retained jobs belong to the session whose call started them:
`tasks/list`, `tasks/get`, `tasks/result`, `tasks/cancel`, the job tools
(`zigars_job_status`, `zigars_job_result`, `zigars_job_cancel`,
`zigars_cancel_status`), `zigars_run_events`, and the `zigars://jobs` and
`zigars://run/events` resources list, read, and cancel only that session's
jobs, and answer "not found" for another session's job id. Requests outside
any session (2026-07-28 requests) and stdio share one job scope.

Connection deadlines bound how long a client can hold a connection while idle,
reading, writing (each SSE write included), or draining. Bodies are capped at
4 MiB (413). SSE streams are bounded too: at most 16 long-lived streams (GET
and `subscriptions/listen`) at once, one GET stream per session, eight SSE
replies per session, and 256 KiB of queued messages per stream; a client that
stops reading is dropped rather than blocking the server, because no thread
ever writes to a stream's socket while holding a server lock. The listener
sets `SO_REUSEADDR` but not `SO_REUSEPORT`, so a restart can rebind at once,
while a second server on the same port still fails with `AddressInUse`.

zigars uses the vendored `mcp` module (a trimmed copy of `mcp.zig` 0.0.5 under
`src/adapters/mcp/protocol/`) for protocol types, JSON-RPC helpers, and
transport primitives, but the server adapter is first-party code under
`src/adapters/mcp/server.zig`. There is no upstream MCP server code in the build. That
keeps the local security boundary auditable: zigars owns request routing,
workspace/tool validation before handler execution, and post-serialization
cleanup of owned tool, resource, and prompt results.

## Threat Matrix

| Boundary | Guarantee | Remaining responsibility |
| --- | --- | --- |
| Workspace paths | Canonical path checks reject symlink escapes and writes outside `--workspace`; reads, scans, deletes, and writes open through the checked parent without following a swapped final symlink. | Choose the intended workspace and inspect generated artifacts before trusting them. |
| Source writes | Mutating tools are preview-first and require `apply=true`; patch sessions also check preimage hashes. | Agents and users decide whether a preview is correct before applying it, and rerun previews after unrelated edits. |
| Generated/vendor paths | Policy tools classify generated, cache, artifact, and vendored paths and route them to source or regeneration steps. Artifact writers never write Zig, ZON, or C-family source or `.git/`. | Maintainers still own generator behavior, dependency policy, and review of regenerated diffs. An artifact written with `apply=true` may still replace an existing non-source file at the chosen path. |
| Command execution | Commands use argv vectors without shell expansion, bounded output/timeouts, and an allowlisted environment; timeouts, cancellation, and output limits terminate the whole process tree. Forwarded zig `args` cannot redirect output, caches, toolchain, build/test logic, or system roots outside the workspace. | `zig build`, profilers, and user-provided commands still execute local project code. |
| MCP transport | stdio is local-process only; HTTP binds only loopback hosts, requires the per-launch bearer token (`Authorization: Bearer`, 401 otherwise), a loopback `Host`, and a same-origin `Origin` when present on every method (the GET that opens an SSE stream included) and a JSON media type on POST, and bounds connections with deadlines and SSE streams by count and queued bytes. | Do not place the HTTP endpoint behind a remote proxy; keep the token file private, and use `--http-no-auth` only for local testing. Processes running as the same user can read the token file. |
| Optional backends | Backend executables come only from startup flags or the startup `PATH`; per-call paths must match them. Backend absence and unsupported capabilities are structured results. | Pin and validate backend versions when release or CI decisions depend on them, and keep untrusted directories off the server's `PATH`. |

See [security-audit.md](security-audit.md) for the release-review checklist.
