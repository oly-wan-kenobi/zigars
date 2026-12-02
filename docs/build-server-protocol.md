# Zig Build Server Protocol (`zig build --listen=-`)

This note evaluates the Zig 0.17 build server protocol as an event source for
`zig_build_events`, `zig_test_events`, and MCP progress notifications. zigars
does not use the protocol yet. The findings below come from Zig 0.17.1
(`lib/compiler/Maker.zig`, `lib/std/zig/Server.zig`, `lib/std/zig/Client.zig`)
and from driving a real `zig build --listen=-` session on a `zig init`
project, a project with a failing test, a project with a compile error, and a
project whose `build.zig` does not compile.

Decision: keep the stderr parsers for now. The protocol gives structured
per-step events and compile errors, but Zig 0.17.1 does not send test failure
details or run-step stderr, and zigars would need a bidirectional process port
that it does not have. Read [Recommended Implementation](#recommended-implementation)
before picking this up again.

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
below addresses steps by the same indices, so that parser is the first
building block of a protocol client.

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

## What zigars Would Gain

- Step events without stderr parsing: every step in the closure with its name,
  owner, and final status, including `skipped` and `skipped_oom`.
- Compile errors as `std.zig.ErrorBundle` instead of regex-parsed stderr, with
  notes and reference traces intact.
- Generated file paths per step (installed binaries, emitted docs).
- Progress: the configuration gives the closure of the requested steps, so
  each `bsp_step_completed` can drive an MCP `notifications/progress` message
  with `progress` = completed steps, `total` = closure size, and the step name
  as `message`. The MCP server already has `Server.sendProgress`.
- A future watch mode (`BuildSteps.flags.watch`) for a persistent rebuild
  session.

## Risks And Gaps

- Missing failure detail (Zig 0.17.1): run-step error messages, stderr, peak
  RSS, and duration are not sent. Switching `zig_test_events` to the protocol
  would drop test names, assertion messages, and stack traces that the stderr
  parser reports today. This is the main blocker.
- Step selection by index: the client must read the configuration first. The
  binary configuration format is tied to the exact Zig release that wrote it,
  so zigars must not load it with its own `std`; it should use the ZON from
  `--print-configuration` and the path equality check above.
- Exit status 0 on failed steps: success must be derived from statuses.
- Process model: the session is interactive (the client writes
  `bsp_build_steps` only after reading `bsp_configuration`, then `exit` after
  `bsp_build_completed`). The `CommandRunner` port runs a command to
  completion with captured output. A protocol client needs a new port with
  stdin writes, incremental framed reads, and the same deadline, cancellation,
  output caps, and process-group kill as `CommandRunner`.
- Progress plumbing: tool handlers receive `(allocator, context, args)` and no
  progress sink. The request's `_meta.progressToken` would need to reach the
  use case through a new port.
- Stability: the protocol is new in Zig 0.17, its messages carry TODOs, and
  `build_system_version` may change. A client must check the handshake version
  and fall back to the stderr path on any mismatch or unknown tag.
- Policy: forwarded `args` must keep rejecting `--listen` (see
  `src/domain/zig/build_flags.zig`); only zigars itself may start a protocol
  session, with a fixed argv.
- Project code: the session runs `build.zig` and then the requested steps, so
  it carries the same `executes_project_code` risk as `zig_build`.

## Recommended Implementation

When Zig sends run-step error messages and stderr in `bsp_step_completed`, or
for build events only:

1. `src/domain/zig/build_protocol.zig`: a pure frame encoder and decoder for
   the messages above, plus an `ErrorBundle` decoder that yields the
   diagnostics shape `compiler_output.zig` already produces. Test it with byte
   fixtures captured from Zig 0.17.1.
2. An interactive process port in `src/app/ports.zig` with an infra
   implementation in `src/infra/process/` that reuses the process-group,
   deadline, and cancellation code.
3. In `zig_build_events` (`command=build` with a step name): resolve the step
   index with `build_configuration.parse`, confirm the configuration path,
   run the session, and return step events plus compile diagnostics. Keep the
   stderr path as the fallback for Zig 0.16, unknown handshake versions, and
   run steps that fail without an error bundle.
4. A progress-sink port fed from `_meta.progressToken`, used by the session to
   emit `notifications/progress` per completed step.
