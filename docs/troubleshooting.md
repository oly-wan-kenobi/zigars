# Troubleshooting

## Formatter Tool Not Found

Call `zigars_capabilities` (its default `view: "index"` lists groups, intents,
and keywords), then search for `fmt`, `formatter`, `formatting`, or `zig fmt`. The formatter tools are
`zig_format` and `zig_format_check`.

## Tool Not Found Or Needs Another Profile

A direct `tools/call` fails with JSON-RPC `-32602` "Tool not found" when the
tool id is retired or the active `--profile` does not register the tool. The
default `core` profile registers 75 of the 262 tools; `--profile standard` and
`--profile full` register more (see [Tool Profiles](../README.md#tool-profiles)).

Call `zigars_tool_search` with the tool name or a few keywords. Each match
reports `registered`, the smallest `profile` that registers it, and
`callable_via_tool_call`. A tool that is read-only and starts no backend,
project code, or user command runs from any profile through
`zigars_tool_call {"name":"<tool>","arguments":{...}}`. Any other tool needs
zigars restarted with the `--profile` it names; `zigars_tool_call` refuses it
with a `tool_requires_profile` error that carries `required_profile` and
`restart_argument`.

If no tool matches, the id may have been retired. Look it up in
[tool-migration.md](tool-migration.md), which lists the replacement call,
usually a merged tool plus a selector argument such as `mode`, `engine`, or
`format`. For ids in that table, the "Tool not found" message and `error.data`
also name the replacement.

## Server Refuses To Serve The Workspace

``zigars: refusing to serve `<dir>` as the workspace`` on stderr, with exit
code 3, means the workspace is your home directory, a directory that contains
it, or a filesystem root. This often happens when `--workspace` is omitted and
the client launches the server from your home directory. Pass
`--workspace /absolute/path/to/zig/project`. To serve the home directory
anyway, add `--allow-broad-workspace`; a filesystem root cannot be served.

`zigars: UnexpandedPlaceholder` means a launcher passed a setting such as
`${user_config.zig_path}` through unsubstituted, usually because the setting
was cleared in the client's extension settings. Set it again (for the MCPB
bundle, `zig` looks Zig up on `PATH`).

## PermissionDenied Or Workspace Errors

Call `zigars_workspace_info` and confirm that `workspace` is the Zig project you
are editing. Prefer workspace-relative paths in tool arguments.

zigars realpaths existing files, existing output paths, and the nearest existing
output parent before accepting a path. Symlinks are allowed only when the real
target stays inside the workspace. Paths such as `linked-dir/new/file.zig` are
rejected when `linked-dir` is a symlink outside the workspace.

The error `code` says why a path was refused: `path_outside_workspace` (it
leaves the workspace, goes through a dangling or looping symlink, or holds a
NUL byte), `path_too_long` (4096 bytes or more as given or once joined to the
workspace root, or a single name longer than the file system allows),
`empty_path`, `protected_source_path` (an artifact output that would overwrite
source or `.git/`), and on Windows `unsafe_windows_path`.

## ZLS Tools Are Unavailable

Run `zigars_doctor` and `zig_version`. Confirm `zls_path` points to a ZLS build
on the configured Zig's release line: ZLS tracks Zig by major.minor, so ZLS
0.17.x pairs with Zig 0.17.x and ZLS 0.16.x with Zig 0.16.x. zigars passes an
absolute `--zig-path` to ZLS as `zig_exe_path`; with a bare `zig`, ZLS uses the
first `zig` on its own `PATH`, which can be a different release than the one
zigars runs. `zigars_doctor` also reports the
configured ZLint, zwanzig, zflame, and diff-folded backend paths for support
logs.
Command-backed tools such as `zig_check`, `zig_build`, and `zig_test` continue
to work without ZLS.

ZLS-only tools report a structured `backend_error` with `configured_path`,
`status`, `restart_attempts`, `last_failure` when available, and `resolution`.
Three tools answer without ZLS instead. When ZLS is unavailable, does not
advertise the capability, fails the request, or answers with an LSP error:

- `zig_document_symbols` returns the parser-backed declarations of the file
  (the `zig_decl_summary` `engine: "ast"` payload; inline `content` is parsed
  when given).
- `zig_workspace_symbols` returns the declarations whose names contain
  `query` from a heuristic line scan of the workspace.
- `zig_diagnostics` runs `zig ast-check` on the saved file and returns the
  `zig_check` command result, with `kind: "zig_diagnostics"`. Its `ok` is the
  check's verdict, `false` when it finds errors, which are listed under
  `diagnostics`. ast-check reports syntax and AST-level errors only, with no
  type checking. A call with inline `content` gets no fallback, because
  ast-check would check the saved file instead of that text.

With ZLS running, `zig_diagnostics` returns ZLS's own diagnostics. A ZLS that
advertises `diagnosticProvider` answers a pull `textDocument/diagnostic`
request. ZLS 0.16 and 0.17 do not advertise it, so zigars syncs the file and
returns the `textDocument/publishDiagnostics` notification ZLS pushes for it.
That result has `method: "textDocument/publishDiagnostics"`,
`delivery: "push"`, and `result: {kind: "full", items}`, the same report shape
as a pull answer. It is the notification sent after the sync when the file was
opened or its content changed, else the cached one for the open file. It falls
back to `zig ast-check` only when no notification arrives within the ZLS
timeout (`--zls-timeout-ms`), with `reason: "zls_request_failed"`.

Such a result has `degraded: true` and a `fallback` object with `backend`,
the LSP `method`, `reason` (`zls_unavailable`, `zls_unsupported_capability`,
`zls_request_failed`, `zls_invalid_response`, or `zls_error_response`),
`source_tool`, and `engine`; a live ZLS answer has neither field. A path
outside the workspace is still an error. `zig_diagnostics_workspace` returns
a short `text` note when no ZLS session is running. Every other ZLS tool
returns the `backend_error`; `zig_check` gives compiler diagnostics without
ZLS. `zls_unsupported_capability` means ZLS initialized but did not advertise
the requested LSP capability; upgrade or reconfigure ZLS for that method.

For project-level version mismatches, call `zig_toolchain_resolve`. It inspects
`.zigversion`, `.tool-versions`, `mise.toml`, `build.zig.zon`, active Zig/ZLS
versions, and common managers such as mise, asdf, zvm, and zigup.

Use `zig_zls_match_check` when you need a focused compatibility result for the
configured Zig and ZLS paths; its `pairing` object names the expected ZLS line
and the ZLS release zigars CI validates with that Zig. Use `zig_toolchain_pin` to preview or write
`.zigars/toolchain.json`, then `zig_toolchain_pin_check` to compare that pin with
the current environment. If ZVM is the project-approved manager,
`zigars_zvm_install_plan` and `zigars_zvm_switch_plan` return explicit commands;
they do not install or switch versions on their own.

Of these tools, only `zig_toolchain_resolve` is in the default `core` profile;
the rest are registered by `--profile full`. The two ZVM plan tools are
read-only, so they also run through `zigars_tool_call` from any profile.
`zig_zls_match_check`, `zig_toolchain_pin`, and `zig_toolchain_pin_check` run
backend commands, so `zigars_tool_call` refuses them with
`tool_requires_profile`; restart zigars with `--profile full` to call them.

For executable checks, call:

```json
{"probe_backends": true, "timeout_ms": 1000}
```

as arguments to `zigars_doctor`. Probe failures include a stable `backend`,
`status`, and `resolution` field for support logs.

Probe results are cached for the current zigars process. Query
`zigars_workspace_info` or `zigars_metrics` to inspect cached backend status
without executing probes again.

If ZLS requests time out, raise the dedicated timeout:

```sh
zigars --zls-timeout-ms 60000
```

A ZLS request that times out (or a message ZLS stopped reading part-way
through) ends that ZLS session: the next ZLS call starts a new one and opens
the tracked documents in it again, so expect the first call after a timeout
to include ZLS startup time. `zigars_metrics` and the ZLS status resource show
the restart attempts and the last failure (`WriteTimeout` when ZLS stopped
reading its input).

A ZLS tool that fails with `InvalidRequest` for a file that exists usually
names a directory, FIFO, socket, or device rather than a regular file; ZLS
document sync reads regular files only.

If a command-backed tool reports `timeout`, pass a larger per-call `timeout_ms`
(up to 3600000) or raise the server default with `--timeout-ms`. Long-running
tools such as `zig_build`, `zig_test`, and `zig_translate_c` already default to
300000 ms because cold Zig compiles often take longer than 30 s. Quick probes
use `--timeout-ms` (30000 by default).

Unsaved documents opened through `zig_document_open` or `zig_document_change` are
retained in process memory and replayed if zigars restarts its ZLS session. Close
documents with `zig_document_close` when a client no longer needs unsaved state.
Use `zig_document_status` for a specific file, or `zigars_metrics` for aggregate
open document count, dirty document count, retained bytes, limits, and last ZLS
replay summary.

A ZLS tool that fails with `code: "document_state_limit"` could not take one
more document: every open document holds unsaved text (documents read from
disk are evicted automatically), the file is over the per-document size limit,
or the retained-text budget is full. Its `resolution` names the case; close
documents with `zig_document_close` and retry. If a ZLS result looks stale
after a file changed on disk, check `zig_document_status`: `dirty: true` means
unsaved text from `zig_document_open`, `zig_document_change`, or a `content`
argument is still in place and hides the file until the document is closed.

A ZLS tool that fails with `code: "zls_document_unreadable"` could not read the
document itself: `file` names a FIFO, directory, or device rather than a
regular file, or (while ZLS is running) a file that is missing or that zigars
may not read. Point `file` at an existing regular Zig source file inside the
workspace. The same missing or denied error before ZLS has started comes from
starting ZLS itself and is reported as a ZLS failure.

## Command Output Is Too Large

Command-backed tools classify timeout, output-limit, executable, and permission
failures in structured results. zigars uses a `truncate_on_limit` policy: if
stdout or stderr exceeds the configured capture limit, it returns the captured
prefix and marks the affected stream with `stdout_truncated` or
`stderr_truncated`. If output limits are reached, run the underlying command
directly for complete logs or narrow the check with file-focused tools such as
`zig_check`.

## HTTP Host Is Rejected

zigars' HTTP transport is local-only. Use stdio for normal agent clients, or
bind HTTP to `127.0.0.1`, `localhost`, or `::1` when a local wrapper needs an
HTTP endpoint. Non-loopback hosts such as `0.0.0.0` are rejected at startup
(`UnsafeHttpHost`): zigars has no remote HTTP mode. Local HTTP requests still
need the bearer token described next.

## HTTP Requests Get 401

Every HTTP request must send `Authorization: Bearer <token>`. Without it the
server answers 401 with `WWW-Authenticate: Bearer realm="zigars"`; with a wrong
token the header adds `error="invalid_token"`.

By default zigars generates a new token at each launch and writes it,
owner-only, to `<cache-dir>/http-<port>.token`, which is
`<workspace>/.zigars-cache/http-8080.token` with the default cache directory
and port. At startup stderr prints the file's path (never the token itself).
Read the token from that file after every restart, or start zigars with
`--http-token-file <path>` so the client can keep a stable token stored in a
private file (32-512 characters: letters, digits, `-._~+/`, trailing `=`).
`--http-no-auth` turns the check off for local testing only: any local process
or user that can reach the port can then call every tool.

## HTTP Requests Get 400, 403, 404, 406, or 415

The HTTP transport follows MCP Streamable HTTP (2025-11-25 sessions and
2026-07-28 session-less requests):

- 400 with `"code":-32020` ("Header mismatch"): a 2026-07-28 request (its
  `params._meta` carries `io.modelcontextprotocol/protocolVersion`) must send
  `MCP-Protocol-Version` equal to that version, `Mcp-Method` equal to the
  body `method`, and, for `tools/call`, `prompts/get`, and `resources/read`,
  `Mcp-Name` equal to `params.name` or `params.uri`. Such a request needs no
  `Mcp-Session-Id`.
- 400 with `"code":-32602` and a message naming
  `io.modelcontextprotocol/clientCapabilities`: every 2026-07-28 request's
  `params._meta` must carry that key, an object (`{}` declares no
  capabilities), next to `io.modelcontextprotocol/protocolVersion`.
- 404 with `"code":-32601` for a 2026-07-28 request: the method was removed
  in that revision (`ping`, `logging/setLevel`, resource subscriptions,
  `tasks/*`).
- A 2026-07-28 `subscriptions/listen` answered with HTTP 200 and error
  `-32600` ("needs a reply stream that carries notifications"): send
  `Accept: application/json, text/event-stream` so zigars can answer with an
  SSE stream.

- 400 with "Mcp-Session-Id header is required": send `initialize` first, then
  send the `Mcp-Session-Id` header it returns on every later request.
- 404 "Session not found": the session ended, either through `DELETE` or
  because it was evicted after 64 newer sessions. Send a new `initialize`
  without the header.
- 400 "unsupported MCP-Protocol-Version": send a supported revision, or omit the
  header.
- 403: the `Origin` header is not `http://<loopback host>:<server port>`, or the
  `Host` header is not loopback. Browser pages on other ports cannot call the
  endpoint.
- 406 on `GET`: a 2025-11-25 session's standalone stream needs
  `Accept: text/event-stream`.
- 415: send `Content-Type: application/json`.

## Quoted `args` Values

Tools with an `args` string support shell-like single quotes, double quotes, and
backslash escaping. Unfinished quotes or trailing escapes are rejected as invalid
arguments instead of being split ambiguously.

## Invalid Tool Arguments

zigars validates MCP tool arguments before running handlers. Invalid calls return
an `argument_error` structured result with:

- `code`: `missing_required_argument`, `invalid_type`, `unknown_argument`,
  `invalid_arguments`, `arguments_too_deep`, `invalid_enum_value`,
  `below_minimum`, `above_maximum`, or `invalid_argument` (a value the tool's
  own checks reject); `zigars_tool_call` adds `unknown_tool` and
  `retired_tool` for its `name` argument
- `field`: the relevant argument name (`name[index]` for a bad array
  element, `name[index].property` for a missing or mistyped property of an
  object element), or `null` for a non-object payload
- `expected` and `actual`: compact JSON type names, or the accepted values or
  bound and the value sent

`invalid_arguments` covers a `tools/call` whose `arguments` is not a JSON
object (an array, string, number, or boolean; `null` and a missing member both
mean "no arguments"), and input a tool handler rejected as a whole.
`arguments_too_deep` means the arguments nest arrays and objects more than 64
levels deep.

Inspect the `tools/list` `inputSchema` for required fields, enums, defaults, and
path hints. Call `zigars_capabilities` when you need grouping or discovery
keywords (`view: "index"`), argument risk (`view: "arguments"`), planning
(`view: "planning"`), or backend setup (`view: "full"`) before retrying.

## Stale Package Or Cache State

Call `zig_package_cache_doctor` when fetch/build errors mention package hashes,
local cache paths, or generated artifact directories. It reports `.zig-cache`,
`zig-out`, `.zigars-cache`, `zig-pkg`, dependency hash risks, and whether cache
directories are unexpectedly tracked by git. It is registered by
`--profile standard` and runs `git`, so `zigars_tool_call` cannot run it under
the default `core` profile; restart zigars with `--profile standard` (or
`full`) to call it.
