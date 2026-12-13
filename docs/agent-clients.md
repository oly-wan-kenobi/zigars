# Agent Clients

Zigars is client-agnostic. Any agent that can launch a local stdio MCP server can
use the same binary, schemas, workspace guard, and structured results.

Prefer stdio for local agent integrations:

```json
{
  "mcpServers": {
    "zigars": {
      "command": "/absolute/path/to/zigars",
      "args": [
        "--transport",
        "stdio",
        "--workspace",
        "/absolute/path/to/zig/project"
      ],
      "env": {}
    }
  }
}
```

Use a pinned `--workspace` for one-project configs. For current-workspace
configs, omit `--workspace` only when the client starts the MCP server with the
active project as its process working directory. Without `--workspace`, zigars
refuses to start when that directory is a filesystem root (`/`), your home
directory, or a directory that contains it, and some clients start servers in
exactly those directories. `--allow-broad-workspace` lifts only the
home-directory refusal (see [security-model.md](security-model.md)).

## Tool Profiles

zigars registers the `core` tool profile unless you pass `--profile`. Pick
the profile by how many tools you want the client to see in `tools/list`:

| `--profile` | Tools | `tools/list` size | Adds |
|---|---|---|---|
| `core` (default) | 75 | about 68 KB | discovery, build/test/check, formatting and edits, ZLS, docs, agent workflows |
| `standard` | 142 | about 150 KB | static analysis, ZLint/zwanzig lint, public API lifecycle, CI reports, trust/safety |
| `full` | 262 | about 274 KB | toolchain/environment, dependencies, releases, profiling and performance, runtime diagnostics, artifacts, observability, rollout |

Add the flag to the server `args`, for example
`"--profile", "standard"`. The tool list is fixed at startup, so restart the
client's server after changing it. In every profile, `zigars_tool_search`
finds any zigars tool (with its `inputSchema`, annotations, and the smallest
profile that registers it) and `zigars_tool_call` runs a read-only one by
name. `zigars_tool_call` refuses tools that write, change ZLS state, or run
project code, user commands, or backends, returning a `tool_requires_profile`
error with the `--profile` to restart with; those tools are only reachable
through `tools/call` under a profile that registers them, so the client's
permission prompt keeps applying. Clients with a small tool budget (for
example opencode or Claude Desktop) should keep `core`.

`zigars_client_config_generate` can preview client config content before you
write it. Use `apply=false` to inspect the generated MCP JSON, Codex TOML,
Claude JSON, Gemini JSON, or Markdown notes; use `apply=true` only after the
target path is correct for the active workspace. Applied configs are registered
with artifact provenance, preimage identity, and a generated content hash. The
tool is in the `full` profile and can write files, so `zigars_tool_call`
refuses it; start zigars with `--profile full` to call it.

## Shared Agent Instructions

Use this instruction block for agents that do not discover MCP tools reliably:

```md
When working on Zig code, prefer zigars MCP tools for Zig version/env, build,
check, test, formatting, ZLS diagnostics, symbols, references, docs, static
analysis, and profiling before falling back to direct shell commands. Source
writes require apply=true. Use tools/list schemas for arguments; query
zigars_capabilities when you need grouping or discovery keywords (view=index),
risk (view=arguments), planning (view=planning), or backend setup (view=full).
When a zigars tool you need is not listed, find it with zigars_tool_search and
run it with zigars_tool_call if it is read-only.
```

After connection, useful first calls are (the last two are `full`-profile
tools; call them directly when the server runs with `--profile full`):

```text
zigars_context_pack {"mode":"standard"}
zigars_agent_guide {"client":"generic"}
zigars_next_action {"goal":"orient in this Zig repository"}
zigars_tool_call {"name":"zigars_workspace_map","arguments":{}}
zigars_tool_call {"name":"zigars_prompt_pack","arguments":{}}
```

`zigars_agent_guide` accepts the client labels `codex`, `claude`, `gemini`,
`hermes`, and `generic`, and a `topic`: `tools` (default) for rules and tool
aliases, `runtime` for runtime principles and core sequences, or `mcp` for MCP
surface guidance. `zigars_workspace_map` and `zigars_prompt_pack` are read-only
`full`-profile tools, so the examples above run them through
`zigars_tool_call`; with `--profile full`, call them directly. Clients that
support completions can
use `completion/complete` for workflow names, resource URIs, command names, and
client names.

## Message Framing And Limits

Over stdio every JSON-RPC message is one line. A line may be at most 4 MiB
(4,194,304 bytes, not counting the newline). A longer line is dropped whole,
through its newline, and answered with `-32600` (Invalid Request) and
`"id": null`: nothing of the line is kept, so its request id is not known.
Split large inputs across calls or pass file paths instead. The HTTP
transport caps a request body at the same size (413).

On both transports:

- A message may nest arrays and objects at most 64 levels deep. A deeper one
  is refused with `-32600`, carrying the request's id when it has one.
- `-32700` (Parse error) is sent only for bytes that are not JSON. JSON that
  is not a JSON-RPC 2.0 request, notification, or response (no
  `"jsonrpc": "2.0"`, a batch array, a fractional id, a request that also
  carries `result` or `error`) gets `-32600`, with the frame's own id when it
  is a string or an integer and the frame is not a malformed response.
- `tools/call` `arguments` must be a JSON object; `null` and a missing member
  both mean "no arguments". Anything else is an `argument_error` result with
  code `invalid_arguments`, and the tool does not run.
- A tool result carries at most 128 levels of nested arrays and objects.
  Deeper values, which only a backend's own output can produce, are replaced
  by a placeholder string.

## Protocol Revisions

One stdio process serves both MCP eras, request by request:

- **2025-11-25 and earlier** (the handshake era): the client sends
  `initialize` and `notifications/initialized`, and the session keeps the
  negotiated version, client capabilities, and log level. Every method
  described in this guide is available, including `ping`, `logging/setLevel`,
  resource subscriptions, and `tasks/*`.
- **2026-07-28**: there is no handshake. Every request carries
  `params._meta["io.modelcontextprotocol/protocolVersion"]` and
  `params._meta["io.modelcontextprotocol/clientCapabilities"]` (optionally
  `clientInfo` and `logLevel`). `server/discover` returns the supported
  versions (2026-07-28 first, then 2025-11-25, 2025-06-18, 2025-03-26, and
  2024-11-05), capabilities, instructions, and cache hints. Results carry
  `resultType: "complete"` and `_meta["io.modelcontextprotocol/serverInfo"]`;
  `tools/list`, `prompts/list`, and `resources/templates/list` are cacheable
  for an hour and public, `resources/list` for an hour and private, and
  `resources/read` is private and immediately stale (`ttlMs: 0`) except for
  the tool catalog resources, which do not change while the process runs.

A 2026-07-28 request may use `server/discover`, `subscriptions/listen`,
`tools/list`, `tools/call`, `resources/list`, `resources/read`,
`resources/templates/list`, `prompts/list`, `prompts/get`, and
`completion/complete`. Everything else, including `ping`, `logging/setLevel`,
`resources/subscribe`, and `resources/unsubscribe` (removed in 2026-07-28),
and the tasks methods, is method-not-found (-32601) for that request while it
keeps working for a handshake session. An unknown version, or a handshake-era
version sent in `_meta`, gets `UnsupportedProtocolVersionError` (-32022)
listing every supported version; a missing or malformed required `_meta` field
gets -32602. A 2026-07-28 request never receives a server-to-client request;
when a tool needs the client, the call ends with an `input_required` result
instead (multi round-trip requests, described under Protocol Feature
Fallbacks below).
Dual-era clients find all this through `server/discover`; the TypeScript SDK
v2 client (`@modelcontextprotocol/client` 2.4.0) negotiates only with
`versionNegotiation: { mode: "auto" }`, over stdio and over the HTTP
transport, which serves 2026-07-28 requests without a session (see below).

`subscriptions/listen` opens a stream (over stdio on the shared channel, over
HTTP as the request's own SSE response): zigars sends
`notifications/subscriptions/acknowledged` with
`_meta["io.modelcontextprotocol/subscriptionId"]` set to the listen request
id and the part of the `notifications` filter it honors, then
`notifications/resources/updated` with the same `_meta` whenever a requested
resource changes. It honors `resourceSubscriptions` for `zigars://jobs`,
`zigars://run/events`, and `zigars://metrics`, which change when a tool call
starts or finishes a job, records run events, or runs a command, and checks
them after every `tools/call`. It never honors `toolsListChanged`,
`promptsListChanged`, or `resourcesListChanged`: those lists are fixed while
the process runs, so the acknowledgment leaves them out and nothing is ever
sent for them. The stream occupies no request slot and blocks nothing else.
Over stdio, send `notifications/cancelled` with the listen id to close it;
over HTTP, close the SSE response (no response follows either way). When the
server exits it answers each open stream with
`{"resultType":"complete","_meta":{"io.modelcontextprotocol/subscriptionId":
<id>}}`. Up to 16 streams may be open; a malformed filter is -32602, and a
reused open id on stdio, a string id over 128 bytes, or a 17th stream is
-32600. Over HTTP the listen request must accept `text/event-stream`;
otherwise it is refused with -32600.

Log messages are per request in 2026-07-28. A request that carries
`_meta["io.modelcontextprotocol/logLevel"]` receives, as
`notifications/message` with a `zigars/<component>` logger, the runtime log
lines zigars writes while handling it on that request's own thread (ZLS
session restarts and document-sync failures), at or above that level and
before its response. Lines from background threads, such as ZLS's own
stderr, belong to no request and go only to a 2025-era session. A request
without the key never receives one, whatever level a 2025-era session on the
same process set. Over HTTP the lines ride the request's SSE response, so a
request answered with a single JSON body receives none. Logging is deprecated in 2026-07-28 and zigars always
writes its diagnostics to stderr, so this is a convenience, not the place to
look for errors.

Requests in either era may carry W3C trace context in `params._meta`:
`traceparent`, `tracestate`, and `baggage` (reserved for OpenTelemetry in
2026-07-28). With a valid `traceparent`, the request joins the caller's
trace: `_meta["dev.zigars/correlation"]` on its result carries the caller's
trace id, the caller's span as `parent_span_id`, a fresh random `span_id`,
and `trace_source: "traceparent"` (`"zigars"` when the server minted the
trace), and the commands the call spawns (Zig, optional backends, project
build and test runs, but not the long-lived ZLS process) get `TRACEPARENT`
with that span as parent plus the request's `tracestate` as `TRACESTATE`. Malformed values are ignored rather than
rejected, as W3C Trace Context asks: an invalid `traceparent` also voids its
`tracestate`, and an invalid `tracestate` alone is dropped. `baggage` is
validated and kept with the request but never passed to a process.

zigars does not implement the `io.modelcontextprotocol/tasks` extension:
`server/discover` lists no extensions and `tasks/*` is method-not-found for a
2026-07-28 request. Long-running commands are ordinary `tools/call` requests
that report `notifications/progress` when given a progress token and stop on
`notifications/cancelled`; `zigars_job_start` also keeps the result under a
job id for `zigars_job_status` and `zigars_job_result`. The job tools are in
the `full` profile, and `zigars_job_start` runs commands, so it needs
`--profile full`.

## Protocol Feature Fallbacks

Zigars publishes richer MCP metadata when a client can use it, but keeps older
clients functional. Clients may ignore `outputSchema` and `resource_link`
content blocks and still consume normal text plus `structuredContent` results.
`zigars_patch_session_apply` asks the client to confirm `apply=true` patch
writes when the client supports elicitation; the existing `apply=true`
argument, workspace guard, generated/vendor policy, and stale-preimage checks
remain mandatory. Clients without elicitation support keep the older
apply-gated behavior.

- A 2025-era session that declared `elicitation` in `initialize` receives an
  `elicitation/create` request; only an accept writes, and a decline, cancel,
  malformed answer, or timeout leaves the files untouched. Over HTTP the
  request rides the call's SSE response and the client POSTs its answer in
  the same session; a call answered with a single JSON body (the client does
  not accept `text/event-stream`) cannot carry it and takes the apply-gated
  path whatever the session declared.
- A 2026-07-28 request that declares form elicitation in
  `_meta["io.modelcontextprotocol/clientCapabilities"]` (`"elicitation": {}`
  or `{"form": {}}`) gets, instead of the tool result,
  `{"resultType":"input_required","inputRequests":{"confirm_apply":{"method":
  "elicitation/create","params":{...}}},"requestState":"..."}` and nothing
  is written. Retry the same call with the same arguments plus
  `"inputResponses":{"confirm_apply":{"action":"accept","content":
  {"confirm":true}}}` and the `requestState` copied unchanged: only then is
  the patch applied. A decline, cancel, `confirm: false`, or a missing
  `confirm` returns the not-applied result. `requestState` is protected
  with HMAC-SHA256 under a key that never leaves the server process and
  binds the tool, the session id, the edited files with their content
  digests, the expected preimages, and a 10-minute expiry; a retry with
  altered or expired state, with state issued for another tool, or with
  different arguments is rejected with -32602, and an `inputResponses`
  entry sent without valid state is ignored (the confirmation is requested
  again). A request that does not declare form elicitation takes the
  apply-gated path without confirmation.

zigars never sends `sampling/createMessage` or `roots/list`, in either era.
MCP 2026-07-28 deprecates sampling and roots: sampled summaries would make
results non-deterministic, so `zigars_failure_fusion` returns the fused
evidence only, and the workspace is the `--workspace` directory, with paths
passed as tool arguments. A client may still declare `sampling` or `roots`;
zigars ignores both, and `notifications/roots/list_changed` changes nothing.

## Codex

Codex uses TOML config. Keep using the focused setup guide and examples:

- [Codex setup](codex.md)
- [examples/codex-global.toml](../examples/codex-global.toml)
- [examples/codex-pinned-workspace.toml](../examples/codex-pinned-workspace.toml)

Use:

```text
zigars_agent_guide {"client":"codex","topic":"runtime"}
zigars_agent_guide {"client":"codex","topic":"mcp"}
```

## Claude Code And Claude Desktop

Claude Code can consume a project `.mcp.json` with the standard `mcpServers`
shape:

```json
{
  "mcpServers": {
    "zigars": {
      "type": "stdio",
      "command": "/absolute/path/to/zigars",
      "args": [
        "--transport",
        "stdio",
        "--workspace",
        "/absolute/path/to/zig/project"
      ],
      "env": {}
    }
  }
}
```

Template: [examples/claude-code.mcp.json](../examples/claude-code.mcp.json).

The same server object can be added with `claude mcp add-json`:

```sh
claude mcp add-json zigars '{"type":"stdio","command":"/absolute/path/to/zigars","args":["--transport","stdio","--workspace","/absolute/path/to/zig/project"],"env":{}}'
```

Claude Desktop uses the same `mcpServers` object shape in its desktop MCP config.
Use absolute executable paths when the desktop app does not inherit the shell
`PATH`.

Use:

```text
zigars_agent_guide {"client":"claude","topic":"runtime"}
zigars_agent_guide {"client":"claude","topic":"mcp"}
```

## Gemini CLI

Gemini CLI reads MCP servers from `settings.json`. Keep `trust` explicit; leave
it `false` until the user understands zigars' workspace and source-write policy:

```json
{
  "mcpServers": {
    "zigars": {
      "command": "/absolute/path/to/zigars",
      "args": [
        "--transport",
        "stdio",
        "--workspace",
        "/absolute/path/to/zig/project"
      ],
      "cwd": "/absolute/path/to/zig/project",
      "timeout": 600000,
      "trust": false
    }
  }
}
```

Template: [examples/gemini-settings.json](../examples/gemini-settings.json).

Use:

```text
zigars_agent_guide {"client":"gemini","topic":"runtime"}
zigars_agent_guide {"client":"gemini","topic":"mcp"}
```

## Hermes And Skill-Based Agents

Hermes distributions and skill systems vary more than Codex, Claude, and Gemini
CLI. Treat zigars as a local MCP server where Hermes exposes MCP server
configuration. If a Hermes skill wrapper is required, keep it thin: pass zigars
JSON-RPC tool results through as structured data and avoid scraping human text.

For wrappers that prefer an HTTP process, start zigars explicitly:

```sh
zigars --transport http --host 127.0.0.1 --port 8080 --workspace /absolute/path/to/zig/project
```

The HTTP transport implements MCP Streamable HTTP for both protocol eras
(2026-07-28 requests and 2025-11-25 sessions) at any path, for example
`http://127.0.0.1:8080/mcp`, answering with single JSON bodies or SSE streams.
zigars supports it as a local loopback endpoint; non-loopback bind hosts are
rejected. Clients should expect the following:

- Every request must send `Authorization: Bearer <token>`. zigars generates
  the token per launch and writes it, owner-only, to
  `<cache-dir>/http-<port>.token` (by default
  `<workspace>/.zigars-cache/http-8080.token`); stderr prints that path, never
  the token. For a client config with a fixed header, start zigars with
  `--http-token-file <path>` and put the same token in the client's headers,
  for example `"headers": {"Authorization": "Bearer <token>"}`. A request
  without the token, or with a wrong one, gets 401 with
  `WWW-Authenticate: Bearer realm="zigars"`. `--http-no-auth` turns the check
  off for local testing only.

- A 2026-07-28 request (its `params._meta` carries
  `io.modelcontextprotocol/protocolVersion`) needs no session: zigars ignores
  a sent `Mcp-Session-Id` and never returns one. It must carry
  `MCP-Protocol-Version` equal to that `_meta` version and `Mcp-Method` equal
  to the body `method`, plus `Mcp-Name` equal to `params.name` for
  `tools/call` and `prompts/get` and to `params.uri` for `resources/read`
  (plain visible ASCII, or `=?base64?<Base64 of the UTF-8 value>?=`). A
  missing, repeated, malformed, or mismatched header gets 400 with
  `HeaderMismatch` (-32020) and the request id. An unsupported version gets
  400 with -32022 and the supported versions, a malformed `_meta` envelope
  400 with -32602, and a method 2026-07-28 does not serve (such as `ping`)
  404 with -32601; every other answer, including a tool's own errors, is
  200. These modern error bodies let a dual-era client detect zigars on its
  first request. A 2026-07-28 notification needs none of the headers and
  gets 202, except that one naming an unsupported version gets 400 with
  -32022, the supported versions, and `"id": null`, and one whose
  `MCP-Protocol-Version` differs from its `_meta` version gets 400 with
  -32020. `MCP-Protocol-Version: 2026-07-28` on a body without the `_meta`
  envelope is a malformed request (400, -32602).
- `initialize` returns an `Mcp-Session-Id` header. Send it on every later
  request: a request without it gets 400, and an unknown or ended session gets
  404 (start a new session with `initialize`). `DELETE` with the header ends the
  session. Each session has its own handshake state, client capabilities, and
  log level; all sessions share one tool runtime. zigars keeps at most 64
  sessions: an `initialize` on a full table evicts the least recently used
  session that has no tool call in progress and no open GET stream (its later
  requests get 404), and gets 503 when every session is busy that way.
- POST bodies must be `Content-Type: application/json`, framed by
  `Content-Length` or chunked transfer encoding, and at most 4 MiB. A
  notification or client response gets `202 Accepted` with no body. A chunked
  body with malformed framing (a chunk size that is not hexadecimal, a missing
  CRLF) gets 400, and one whose chunks add up to more than 4 MiB gets 413.
  A chunked request that also sends `Content-Length` is read by its chunked
  framing, and the connection closes after the reply.
- A request head must be well formed: every header line is `name: value` and
  ends with CRLF, and exactly one `Host` header names the loopback host,
  optionally followed by `:port`. A malformed head gets 400, a missing,
  repeated, or non-loopback `Host` 403. A `GET` must not carry a body (400).
  Each of these answers closes the connection.
- In a session, `MCP-Protocol-Version`, when sent, must be a supported
  revision (2025-11-25, 2025-06-18, 2025-03-26, or 2024-11-05). Without it,
  2025-03-26 is assumed.
- A `tools/call` whose `Accept` lists `text/event-stream` (as
  `application/json, text/event-stream`, which MCP clients send) is answered
  with an SSE stream (`Content-Type: text/event-stream`, chunked): the call's
  `notifications/progress` (with a progress token), its
  `notifications/message` log lines (a 2025-era session's level, or a
  2026-07-28 request's `logLevel`), and a 2025-era session's
  `elicitation/create` (answer it with a POST in the same session), then the
  JSON-RPC response, which ends the stream. Events carry no ids; streams are
  not resumable and `Last-Event-ID` is ignored. A 2026-07-28
  `subscriptions/listen` is answered the same way and stays open. Every other
  request, and any request from a client that does not list
  `text/event-stream`, gets one JSON body exactly as before. A session has at
  most 8 POST streams open at once; further calls get JSON bodies.
- A 2025-era session may open one standalone stream with `GET` (with
  `Accept: text/event-stream`, else 406; a second gets 409). It carries the
  messages that belong to no request: `notifications/resources/updated` for
  the session's `resources/subscribe` subscriptions and the session's log
  lines from background threads, or from calls answered with JSON. Open it
  after `notifications/initialized`, as the SDK clients do; without it those
  messages are dropped. Host, Origin, and bearer checks apply to GET as to
  POST. GET and listen streams together are limited to 16: a further GET gets
  503, and a further `subscriptions/listen` gets 200 with a -32600 error. An
  idle stream carries an SSE comment every 15 s. `DELETE` ends the session,
  closes its GET stream, and cancels its running tool calls.
- While a command-backed tool call runs, the server keeps answering: `ping`,
  list, read, and `notifications/cancelled` requests, and calls to read-only
  tools, are served at once; other tool calls and `shutdown` wait their turn
  in arrival order. `notifications/cancelled` for a 2025-era session's call
  stops it (its subprocess tree is terminated) or drops it while it still
  waits for its turn (its POST then gets a -32000 error, or its stream ends
  without a response). A 2026-07-28 call answered with an SSE stream is
  cancelled when the client closes the stream, as 2026-07-28 requires; a
  2025-era call keeps running when its stream drops, as 2025-11-25 asks
  ("Disconnection SHOULD NOT be interpreted as the client cancelling its
  request"). The server notices a closed connection within about 100 ms on
  Linux, macOS, and the BSDs, also when the client only half-closes it after
  sending the request; elsewhere at its next write.
- Requests whose `Origin` is not the server's own origin (`http://`, a loopback
  host, and the bound port) get 403. Requests whose `Host` is not loopback get
  403 too.

Use:

```text
zigars_agent_guide {"client":"generic","topic":"runtime"}
zigars_agent_guide {"client":"generic","topic":"mcp"}
```

If an agent can only run shell commands and cannot speak MCP, zigars currently
does not expose individual MCP tools as CLI subcommands. Use direct Zig commands
or a small MCP bridge for that client rather than parsing zigars server stdout.

## Client Validation

Before recommending a client profile publicly, capture a short smoke transcript
for that client: startup, `tools/list`, `zigars_capabilities`, `zigars_workspace_info`,
one read-only Zig command, one docs/static-analysis call, and one preview-first
source-write tool without `apply=true`. The transcript should show the command
path, workspace path, and whether the client preserved structured MCP result
fields.

Use `zigars_adoption_pack` for the initial evidence bundle, then
`zigars_smoke_plan` to list client and backend smoke scenarios. If public
backend support is part of the recommendation, feed observed backend
conformance JSON into `zigars_conformance_report`; do not treat configured paths
or planning output as proof that an optional backend works. All three are
`full`-profile tools: under a smaller profile, run the read-only
`zigars_adoption_pack` and `zigars_smoke_plan` through `zigars_tool_call`;
`zigars_conformance_report` can write a report, so it needs `--profile full`.

Client launch environments differ. A profile is mature only when path handling,
workspace selection, stdio framing, refresh after tool changes, and structured
result display are verified in that client instead of inferred from another
client's behavior.

## Operational Checks

- Restart the client after changing MCP config so it refreshes `tools/list`.
- Use absolute paths for `zigars`, `zig`, `zls`, and optional backends when the
  client process does not inherit an interactive shell environment.
- Keep `--zls-path` on the `--zig-path` release line: ZLS 0.17.x with Zig
  0.17.x, ZLS 0.16.x with Zig 0.16.x. zigars supports projects on both lines;
  `zig_zls_match_check` (`--profile full`; it runs the Zig and ZLS probes, so
  `zigars_tool_call` refuses it) confirms the pairing.
- Call `zigars_workspace_info` first when paths resolve unexpectedly.
- Call `zigars_doctor {"probe_backends":true,"timeout_ms":1000}` when backend
  tools are missing or executable paths are unclear.
- Use `zigars_job_start`, `zigars_job_result`, `tasks/list`, or `tasks/result`
  when the client wants retained build/test evidence instead of a one-shot tool
  response. `zigars_job_start` needs `--profile full`.
- Use `zigars_resource_query` (`full` profile, read-only, so reachable through
  `zigars_tool_call`) or `resources/read` for `zigars://jobs`,
  `zigars://run/events`, `zigars://workspace/roots`, and dynamic
  `zigars://file/{+path}/...` resources (raw `src/main.zig` or encoded
  `src%2Fmain.zig` paths both work).
- Keep source writes explicit: source-mutating tools remain preview-first until
  `apply=true` is present in the tool arguments.
