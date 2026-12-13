# Zig Build Server Protocol (`zig build --listen=-`)

This note describes the Zig 0.17 build server protocol and how zigars uses it
as an event source for `zig_build_events` and MCP progress notifications. The
findings come from Zig 0.17.1 (`lib/compiler/Maker.zig`,
`lib/std/zig/Server.zig`, `lib/std/zig/Client.zig`) and from driving real
`zig build --listen=-` sessions on a `zig init` project, a project with a
failing test, a project with a compile error, and a project whose `build.zig`
does not compile.

Decision: implemented for builds, not for tests. `zig_build_events` with
`command=build` and step names in `args` builds a Zig 0.17+ project over the
protocol (see [Implementation](#implementation)): per-step events, compile
errors decoded from error bundles, and one `notifications/progress` per
finished step. The stderr parsers stay: they answer Zig 0.16 projects, every
other `zig_build_events` command, `zig_test_events` (Zig 0.17.1 does not send
test failure details or run-step stderr), and every case the protocol cannot
fully answer ([Fallbacks](#fallbacks)).

## Related: `--print-configuration`

Zig 0.17 split `zig build` into a configure phase, which runs `build.zig` and
records a binary `std.Build.Configuration`, and a make phase. Two flags expose
the configure result and exit before the make phase:

- `--print-configuration` prints the configuration as ZON: `default_step`,
  `top_level_steps` (name to step index), `steps` (name, owner package,
  dependency indices, and a per-tag payload such as a top-level description,
  a compile step's kind and root name, or a run step's producer),
  `path_deps`, `unlazy_deps`, `system_integrations`, and `available_options`
  (the `-D` options with type and description). It prints no module table.
- `--print-configuration-path` prints the cache path of the binary
  configuration, for example `.zig-cache/c/f27e5563975deced9465b13b2da0aa6a`.

`zig_build_graph`, `zig_build_targets`, and `zig_build_options` use
`--print-configuration` on Zig 0.17+ (see
`src/domain/zig/build_configuration.zig` and
`src/app/usecases/static_analysis/compiler_build_graph.zig`). The protocol
below addresses steps by the same indices, and the protocol client
(`src/app/usecases/validation/build_protocol_events.zig`) uses that parser to
map step names to them.

## Wire Format

Every message in both directions is a little-endian header followed by a body:

```text
Header { tag: u32, bytes_len: u32 }   // bytes_len excludes the header
```

The build server protocol uses tags from `0x8000_0000` up; the lower tags
belong to the compiler and test-runner protocols that share `std.zig.Server`.
`std.zig.Server.build_system_version` is `1` and is bumped on incompatible
changes.

Server to client (`std.zig.Server.Message.Tag`):

| Tag | Name | Body |
| --- | --- | --- |
| `0x80000000` | `bsp_handshake` | `Handshake { version: u32, flags: u32 }` (8 bytes). Flag bit 0 is `file_system_watch_supported`. |
| `0x80000001` | `bsp_configuration` | UTF-8 path of the binary configuration, relative to the build root. |
| `0x80000002` | `bsp_configuration_failed` | `ErrorBundle { extra_len, string_bytes_len }`, then `extra: [extra_len]u32`, then `string_bytes`: the `build.zig` compile errors as a `std.zig.ErrorBundle`. |
| `0x80000003` | `bsp_build_started` | none |
| `0x80000004` | `bsp_build_completed` | none |
| `0x80000005` | `bsp_step_started` | `u32` step index |
| `0x80000006` | `bsp_step_completed` | `BuildStepCompleted { step_index: u32, status: u32, error_bundle: { extra_len, string_bytes_len }, generated_files_len: u32 }`, then the error bundle, then `generated_files_len` × `GeneratedFile { index: u32, path_len: u32 }`, then for each file a `PathPrefix` byte and the sub path. |

`status` is `success`, `failure`, `skipped`, or `skipped_oom` (0 to 3).
`BuildStepCompleted` has TODO slots for `result_error_msgs`, `result_stderr`,
`result_peak_rss`, and `result_duration_ns`; Zig 0.17.1 sends none of them.

Client to server (`std.zig.Client.Message.Tag`):

| Tag | Name | Body |
| --- | --- | --- |
| `0x00000000` | `exit` | none; the server exits cleanly |
| `0x80000000` | `bsp_build_steps` | `BuildSteps { step_count: u32, flags: u32 }` (flag bit 0 is `watch`), then `step_count` × `u32` configuration step indices |

## Session Flow

1. Start `zig build --listen=-` in the build root with no step names. Step
   names on the command line are rejected ("build steps must be provided over
   the protocol instead of using CLI arguments"), and `--listen` cannot be
   combined with `--watch` or `--fuzz`.
2. The server sends `bsp_handshake`, runs the configure phase, and sends
   `bsp_configuration` (or `bsp_configuration_failed`, after which it prints a
   TODO message to stderr and exits with status 1).
3. The client sends `bsp_build_steps` with configuration step indices.
4. The server sends `bsp_build_started`, then `bsp_step_started` and
   `bsp_step_completed` for every step in the requested closure as the steps
   run (concurrently, so starts and completions interleave), then
   `bsp_build_completed`.
5. The client may request more builds, or send `exit`. The process exits with
   status 0 even when steps failed; the statuses are the only failure signal.

Observed trace for `test` (step 3) on a `zig init` project:

```text
bsp_handshake {version 1, flags 1}
bsp_configuration ".zig-cache/c/f27e5563975deced9465b13b2da0aa6a"
-> bsp_build_steps [3]
bsp_build_started
bsp_step_started 9 "compile test debug native"
bsp_step_started 10 "compile test debug native"
bsp_step_completed 10 success (1 generated file)
bsp_step_started 7 "run test"
bsp_step_completed 7 success
bsp_step_completed 9 success (1 generated file)
bsp_step_started 6 "run test"
bsp_step_completed 6 success
bsp_step_started 3 "test"
bsp_step_completed 3 success
bsp_build_completed
-> exit
```

Observed behavior in the other scenarios:

- A compile error in `src/main.zig` arrives as a structured `ErrorBundle` on
  the failing compile step (source path, line, column, message, and source
  line), the dependent run step completes with `failure`, and the top-level
  step completes with `failure`.
- A failing unit test only marks the `run test` step `failure`. The error
  bundle is empty and nothing is written to stderr: the test name, the
  `expected 1, found 2` message, the stack trace, and the pass/fail counts are
  all lost. A plain `zig build test` prints all of them.
- A `build.zig` compile error produces `bsp_configuration_failed` with the
  error bundle, then exit status 1.
- The `bsp_configuration` path equals what `zig build
  --print-configuration-path` prints for the same arguments, and changes when
  `-D` arguments change. A client can use that to confirm that indices read
  from `--print-configuration` belong to the configuration the server loaded.

## Implementation

`zig_build_events` with `command=build` uses the protocol when `args` names at
least one step, holds nothing but step names and `-D` options, and the
project's `zig version` (the cached toolchain probe) is 0.17 or newer:

1. `zig build --print-configuration [-D...]` (ZON, parsed by
   `src/domain/zig/build_configuration.zig`) turns the step names into
   top-level step indices and gives the closure of the requested steps, which
   sizes progress. `zig build --print-configuration-path [-D...]` gives the
   configuration the session must load.
2. `zig build --listen=- [-D...]` starts the session through the
   `InteractiveProcess` port (`src/app/ports.zig`), implemented in
   `src/infra/process/interactive.zig` with the command runner's process-tree
   termination, one deadline for the whole session (`timeout_ms`), the
   request's cancellation token, the managed child environment, bounded stdout
   (64 MiB) and stderr (64 KiB kept, the rest drained), and every blocking call
   inside the token's `beginBlocking`/`endBlocking`, so zigars serves
   `resources/read` and `tasks/*` while the build runs, over stdio and over
   HTTP.
3. zigars checks the handshake version, compares `bsp_configuration` with the
   configuration path, sends `bsp_build_steps`, reads `bsp_step_started` and
   `bsp_step_completed` until `bsp_build_completed`, sends `exit`, and waits
   for the build runner to exit. Each completed step reports a
   `cancellation.StepProgress` through the session, which the call's worker
   (the stdio worker, or the worker an HTTP request adopts, whose progress
   rides the call's SSE response) turns into `notifications/progress` with `progress` = finished steps and
   `total` = closure size (offset by any time-based progress sent earlier in
   the call, so `progress` keeps increasing), and the step name and status as
   `message`.
4. Frames and error bundles are decoded by `src/domain/zig/build_protocol.zig`,
   a pure, bounds-checked decoder that never trusts a length or an index from
   the subprocess and does not use zigars' own `std.zig` types. Diagnostics
   come out in the `compiler_output.CompilerLine` shape (severity, path, line,
   column, message, raw) plus the source line, notes, reference trace, and
   repeat count. `src/domain/zig/fixtures/build_protocol_*` holds byte
   captures of real Zig 0.17.1 sessions that pin the decoder and the use case;
   the only edit is a same-length placeholder for the absolute Zig install
   directory inside one reference trace.

`--listen=-` is added by zigars only, after the caller's `args` passed the
build-flag policy (`src/domain/zig/build_flags.zig` still rejects `--listen`
in `args`). Step names never reach the command line: they travel as indices
over the protocol.

The result keeps the `zig_build_events` shape (`kind`, `ok`, `argv`, `events`,
`compiler`, `tests`, `timings`, `summary`, `confidence`, `limitations`; the
`compiler` object is built from the decoded diagnostics, and `tests` and
`timings` stay empty) with `parsing_basis:
"build_protocol"`, `argv` set to the equivalent command a person can run
(`zig build <args>`, the caller's step names and `-D` options in their order,
which is also what `compiler.next_command` and `tests.rerun_commands` hold),
`protocol_argv` set to the `zig build --listen=- [-D...]` session zigars
drove, one `build_step` event per finished step and one
`compiler_error` event per diagnostic, `diagnostics_text` (the diagnostics in
the compiler's text layout), and a `build_protocol` object: `status` (`used`,
`fallback`, `not_attempted`, `error`), `reason_code` and `reason`,
`zig_version`, `requested_steps`, `handshake_version`, `configuration_path`,
`configuration_failed` with `configuration_diagnostics`, `step_total`,
`steps_completed`, `build_completed`, `session_exit_code`, `session_stderr`,
and `steps` (index, name, tag, status, start and completion order,
`diagnostics`, `compile_log`, `generated_files` with their path prefix).
`ok` is true only when every requested step succeeded. A `build.zig` that does
not compile is answered from `bsp_configuration_failed` with its diagnostics.

### Fallbacks

The stderr path (`zig build <args>`) runs instead, and the result carries
`build_protocol` with `status` and `reason_code`, when:

- `not_attempted`: the project Zig is 0.16 or older
  (`zig_without_build_protocol`) or unknown (`zig_version_unknown`), `args`
  holds another flag such as `--summary` (`unsupported_args`), no step is named
  (`no_step`), or the runtime has no session port (`no_session_port`);
- `fallback`: a step name is not a top-level step (`unknown_step`), the
  configuration cannot be read (`configuration_unreadable`,
  `configuration_unavailable`, `configuration_path_unavailable`), the session
  cannot start (`session_unavailable`), the handshake announces another
  version (`handshake_version`), the session loaded another configuration
  (`configuration_changed`), a message is unknown or malformed
  (`unexpected_message`, `malformed_message`), the build runner closed its
  output before the build completed, for example on a `-D` option it rejects
  (`session_ended`), or a step failed without an error bundle while everything
  it depends on succeeded (`step_failed_without_error_bundle`: a failing test
  or a run step's exit code, which Zig 0.17.1 does not describe). The
  completed session's step events stay in `build_protocol.steps`.

A session that times out, is cancelled, or exceeds an output limit is not
re-run: the result is an error (`ok: false`, `error_kind`) with
`build_protocol.status: "error"`.

### Remaining Gaps

- Tests: `zig_test_events`, `command=build-test`, and the default step keep
  stderr parsing; Zig 0.17.1 sends no test names, assertion messages, stack
  traces, or run-step stderr, so a failing run step is re-run with stderr
  parsing, which repeats the run (compiles are cached).
- Zig 0.17.1 sends no step durations or peak memory (`result_duration_ns`,
  `result_peak_rss` are TODOs in `BuildStepCompleted`).
- Watch mode (`BuildSteps.flags.watch`) is not used.
- Each protocol run starts three processes (two configuration reads and the
  session); the configuration reads hit Zig's cache after the first run.
- The live evidence is from Linux; the Windows process-tree path is shared
  with the command runner but this session flow was not run there.
