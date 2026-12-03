# Changelog

## Unreleased (planned 0.3.0)

Everything on the integration branch since `v0.2.0`. Package versions are
still `0.2.0`; they are bumped when 0.3.0 is cut. This release changes the
MCP tool surface, the default tool profile, the toolchain used to build
zigars, and several security defaults, so read the upgrade notes first.

### Upgrade notes (breaking)

- **Tool ids.** The manifest shrinks from 316 tools at 0.2.0 to 260.
  Overlapping tools were merged into selector-driven tools and stub tools
  were removed; every retired id is listed with its replacement call in
  [docs/tool-migration.md](docs/tool-migration.md). A `tools/call` for a
  retired id fails with "Tool not found" and carries `retired_tool`,
  `replacement`, `replacement_arguments`, and `note` in `error.data`;
  `zigars_tool_call` answers a retired name with a `retired_tool` argument
  error with the same fields.
- **Default profile.** Without `--profile`, zigars now registers the `core`
  profile: 75 tools, about 68 KB of `tools/list` (build, test, check,
  formatting and edits, ZLS, docs, and agent workflows). `--profile standard`
  (142 tools) adds static analysis, lint, public API, CI-report, and trust
  tools; `--profile full` registers all 262. Every profile registers
  `zigars_tool_search`, which finds any tool with its schema and the smallest
  profile that registers it, and `zigars_tool_call`, which runs read-only
  tools the profile does not register.
- **Building zigars needs Zig 0.17.1** (`minimum_zig_version` 0.17.0).
  zigars still drives projects on Zig 0.16.x and 0.17.x through
  `--zig-path`; pair ZLS by major.minor (ZLS 0.17.0 with Zig 0.17.x, ZLS
  0.16.1 with Zig 0.16.x).
- **Spawned commands get an allowlisted environment** (PATH, HOME, locale,
  temp and cache directories, `ZIG_*`, and a few platform variables) instead
  of the whole server environment. `--inherit-env` restores full inheritance
  for zigars-managed commands; `zig_profile_run` always uses the allowlist.
- **Only server-configured executables run.** Optional backends come from
  `--backend-path <name>=<path>` (or PATH by name), extra Zig toolchains for
  `zig_matrix_check` from `--extra-zig-path`, and per-call path arguments
  such as `lldb_path` must equal the configured path. argv is spawned
  verbatim; zigars no longer re-launches non-executable `#!` files through
  their interpreter.
- **Workspace scope.** The server refuses to start on a filesystem root, the
  home directory, or a directory that contains it. `--allow-broad-workspace`
  lifts the home-directory refusal only. The MCPB bundle no longer defaults
  the workspace to `${HOME}`; it is required, and the bundle gains
  `zig_path` and `profile` settings.
- **Forwarded zig flags.** Every tool that forwards `args` to zig rejects
  flags that escape the workspace or replace the toolchain, build logic, or
  test executor (`--prefix`, `--cache-dir`, `--zig-lib-dir`, `--build-file`,
  `--test-cmd`, `--sysroot`, and similar), the `--listen` compiler server,
  and the build web interface (`--webui`, bare `--fuzz`, `--time-report`).
- **Writes.** `zig_zon_dep_sync` runs `zig fetch` only with `apply=true` (the
  preview returns the planned command) and refuses `file://` URLs. Artifact
  writers cannot overwrite protected source files (Zig, ZON, and C-family
  sources outside `.zigars-cache/` and `zig-out/`, and anything under
  `.git/`), and `zig_flamegraph`, `zig_flamegraph_diff`, and
  `zig_analysis_graphs` write elsewhere than `.zigars-cache/` or `zig-out/`
  only with `apply=true`.
- **Schemas and validation.** Input schemas are closed
  (`additionalProperties: false`), every declared JSON type is enforced
  exactly, and list arguments (`edits`, `files`, `symbols`, `changed_files`,
  lint findings, and others) are JSON arrays; the old string forms are still
  accepted where they were before.
- **`initialize` and resources.** The trust manifest link moved from a
  top-level `zigars` field to `_meta["dev.zigars/trustManifest"]`. Resource
  and template `name`s are identifiers (`trust-manifest`, `jobs`, ...) with
  the old display names as `title`. Every `listChanged` flag is `false`.
- **No MCP sampling or roots.** Both are deprecated in MCP 2026-07-28.
  `zigars_failure_fusion` drops its `summarize` argument (passing it is now
  an unknown-argument error) and never sends `sampling/createMessage`;
  `sampling_used`, `sampling_status`, `sampled_summary`, and
  `summary_unavailable_reason` are gone from results and from the
  `analysis_result` output schema. zigars no longer sends `roots/list` after
  the handshake or on `notifications/roots/list_changed`: the workspace is
  `--workspace`, and `zigars_roots_sync` takes roots as its `roots` argument.
- **HTTP needs a bearer token.** Every request to `--transport http` must
  send `Authorization: Bearer <token>`; anything else gets 401 with
  `WWW-Authenticate: Bearer realm="zigars"`. zigars generates the token per
  launch and writes it, mode 0600, to `<cache-dir>/http-<port>.token`
  (stderr prints the path, never the token; a `shutdown` request, Ctrl-C,
  or SIGTERM removes it).
  `--http-token-file <path>` supplies a fixed token for client configs, and
  `--http-no-auth` restores unauthenticated loopback HTTP for local testing.
  The trust manifest's `http_transport.authentication` is now `bearer`,
  `none`, or `not_applicable`, with details under `bearer_token`.
- **HTTP streams.** The HTTP transport answers SSE-accepting `tools/call`
  requests with `text/event-stream` responses, serves a session GET stream,
  and advertises `logging` and `resources.subscribe`. `GET` no longer
  returns 405 with `Allow: POST, DELETE`: it is 406 without
  `Accept: text/event-stream`, 400/404 without a valid session, and an SSE
  stream otherwise; other unsupported methods get 405 with
  `Allow: GET, POST, DELETE`. Clients that send only `Accept:
  application/json` keep single JSON bodies.
- **`resources/subscribe` to an unwatched resource** (anything but
  `zigars://jobs`, `zigars://run/events`, and `zigars://metrics`) is
  acknowledged instead of failing with -32602: the empty result carries
  `_meta["dev.zigars/subscription"]` with `watched: false` and the watched
  resources, and no update is ever sent for it.
- **Startup flags without a value** (`--inherit-env`,
  `--allow-broad-workspace`, `--http-no-auth`) given as `--flag=value` now
  fail with `UnexpectedFlagValue` instead of `UnknownArgument`; every flag
  that takes a value accepts `--flag=value`.
- **Suggested commands are shell-quoted.** Command strings that carry a
  workspace path, file, step name, or test filter quote it as one POSIX shell
  word when it needs quoting (plain paths are unchanged), and a
  `zig_build_graph` step whose name starts with `-` has `command: null`.
  Clients that split these strings on spaces should parse them as shell
  words.
- **`zig_build_events` on Zig 0.17+** with `command: "build"` and step names
  in `args` returns `parsing_basis: "build_protocol"` and a new
  `build_protocol` object instead of stderr-parsed events; the `compiler`,
  `tests`, and `timings` keys are kept, and `build_protocol.status` says when
  stderr parsing was used instead.

### Fixes from the documentation audit

- **Every retired id now names its replacement.** The 13 ids removed before
  the migration table existed (the seven `*_json` twins,
  `zig_coverage_map`, `zig_coverage_diff`, `zig_coverage_budget_check`, and
  the three `*_elicit` aliases) answered with a bare "Tool not found". They
  now carry `retired_tool`, `replacement`, `replacement_arguments`, `note`,
  and `migration_guide` like the other 48, and
  [docs/tool-migration.md](docs/tool-migration.md) lists them.
- **`zig_document_symbols` and `zig_workspace_symbols` answer without ZLS.**
  The promised parser fallback ran only on an internal error, so an
  unavailable ZLS returned `backend_error`. Now, when ZLS is unavailable,
  lacks the capability, fails the request, or answers with an LSP error,
  `zig_document_symbols` returns the parser-backed declarations of the file
  (parsing inline `content` when given) and `zig_workspace_symbols` the
  matching declarations from a heuristic workspace scan. Both results carry
  `degraded: true` and a `fallback` object (`backend`, `method`, `reason`,
  `source_tool`, `engine`); a valid ZLS answer, even an empty one, and path
  errors are returned as before.
- **`zig_diagnostics` falls back to `zig ast-check`.** It had the same bug:
  its promised ast-check fallback never ran when ZLS was unavailable. In the
  same cases as the symbol tools, it now runs `zig ast-check` on the saved
  file and returns that `zig_check` result with `kind: "zig_diagnostics"`,
  `degraded: true` and a `fallback` object. `ok` stays the check's verdict.
  A call with inline `content` gets no fallback, since ast-check would check
  the saved file instead.
- **`zig_diagnostics` returns ZLS diagnostics with a live ZLS.** It sent a
  pull `textDocument/diagnostic` request, which ZLS 0.16 and 0.17 do not
  support (they do not advertise `diagnosticProvider`) and answer with null,
  so a live ZLS returned `result: null` even for a file with syntax errors.
  Without `diagnosticProvider`, it now syncs the file and returns the
  `textDocument/publishDiagnostics` notification ZLS pushes for it, as
  `result: {kind: "full", items}` with `delivery: "push"`. That is the
  notification sent after the sync when the file was opened or its content
  changed, else the cached one for the open file. Inline `content` works
  this way too. If no notification arrives within the ZLS timeout, it falls
  back to `zig ast-check` as above. The real-ZLS conformance check now fails
  on a diagnostics answer without `result.items`.
- **HTTP client configs connect.** `zigars_client_config_generate` with
  `transport: "http"` emitted a stdio launch command (Codex TOML) or mixed
  `command`/`args` with `url` (JSON kinds). HTTP configs now describe only
  the endpoint and bearer auth: Codex TOML `url` plus
  `bearer_token_env_var = "ZIGARS_HTTP_TOKEN"`; Claude and generic MCP JSON
  `type: "http"`, `url`, and `headers.Authorization`; Gemini `httpUrl` and
  `headers`. The URL is `http://<host>:<port>/mcp` (IPv6 hosts bracketed).
  The result adds `http_connection` (URL, header, token variable, token
  file); start the server with `server_argv`. stdio configs are unchanged.
- **`zigars_capabilities` counts the active profile.** `registered_tool_count`
  reported the manifest total (262) under every profile. It now counts the
  tools the active `--profile` registered (75 under `core`) next to a new
  `active_profile`; the total is `manifest_tool_count`, also in the
  `zigars://tools/capabilities` and `zigars://tools/schema` catalogs and in
  `zigars_tool_index_check`, which called it `registered_tool_count`.
- **Ctrl-C and SIGTERM remove the HTTP token file.** Only a `shutdown`
  request did; a signal left `<cache-dir>/http-<port>.token` behind. The
  generated file is now also removed on SIGINT and SIGTERM (on Windows
  Ctrl-C, Ctrl-Break, closing the console, logoff, and shutdown), only while
  it still holds that run's token, and the signal then ends the process as
  before; a signal ignored at startup stays ignored. A `--http-token-file`
  is never removed, and a killed server's file is replaced on the next
  launch on that port.

### Before this cycle's integration branch (20 commits on `main`)

- Removed the `*_elicit` compatibility aliases of the setup, profile, and
  backend guidance tools (breaking, eb3485d).
- Merged the seven `*_json` docs and analysis twins into their text tools
  with `output_format: "text" | "json"` (breaking, d3c3f2b).
- Merged the read-only coverage map, diff, and budget tools into
  `zig_coverage` with `mode` (breaking, 38a2cc2).
- Bounded consecutive ZLS restart failures so a broken ZLS no longer
  respawns forever.
- Added the skill tool-reference drift gate, `QUICKSTART.md`,
  `docs/INDEX.md`, the skills inventory, a release-asset verification gate
  before `npm publish`, and a Windows release gate.
- Fixed buffered nested inbound requests during protocol helper waits,
  transport-frame leaks, leak and double-free paths in domain parsing and
  ZLS responses, and dropped `$schema` from output schemas.
- npm shim: reuse the verified cache, install atomically, retry transient
  download failures, and parse flags correctly.
- `--port 0` is rejected; split the validation, static-analysis, and lint
  modules into focused files.

### Bugs and security on Zig 0.16 (Phase 1)

The Gate 1 merge (8d1c55b) with its follow-up fixes, ending at 116ae08, was
verified on Zig 0.16.0 and is a candidate for a 0.2.1 patch release.

- Spawned commands: allowlisted environment, argv spawned verbatim, the
  whole process tree terminated on timeout, cancel, and output limit, and
  timeouts and cancellation kept in force after a command closes its output.
- Long-running tools (build, test, translate-c, validation runs, and
  others) default to a 5-minute timeout; `timeout_ms` is capped at 1 hour.
- Security fixes listed in the upgrade notes: configured-only backends,
  forwarded-flag denylist, apply-gated `zig fetch`, artifact output
  confinement, broad-workspace refusal, and symlink-safe sandboxed reads
  (files are opened through a verified parent without following symlinks).
- `structuredContent` conforms to every declared `outputSchema`, so SDK
  clients that validate results no longer reject static-analysis calls.
- stdio stays responsive (ping, tools/list) while a cancellable tool runs.
- The HTTP transport follows Streamable HTTP 2025-11-25: 202 for
  notifications and responses, per-session `Mcp-Session-Id` with DELETE,
  per-session lifecycle and log level, and a request gate so one client
  cannot wedge another.
- File resource templates are `zigars://file/{+path}/...` (RFC 6570
  reserved expansion) and the path is decoded once, so SDK-built URIs
  resolve; task timestamps are ISO 8601, task-augmented tool calls are no
  longer advertised, and `resources/read` allocations use a per-request
  arena.
- `zig_zon_dep_sync` writes the bare hash `zig fetch` prints.
- HTTP smoke and stdio fixtures fail on server leak reports.

### Zig 0.17 and the toolchain support window

- zigars builds with Zig 0.17.1 and drives Zig 0.16.x and 0.17.x projects.
  The backend catalog, `zig_zls_match_check`, `zig_toolchain_resolve`, and
  the env pack report the Zig/ZLS release pairing, and zigars hands the
  configured Zig to ZLS as `zig_exe_path`.
- Parser-backed results report a parser/toolchain version mismatch;
  `-Doptimize` hints use the project's Zig release spelling.
- Bundled builtin and language-reference data is keyed by Zig release, and
  `zig_io_migration_scan` gains a Zig 0.16 to 0.17 table.
- `zig_build_graph`, `zig_build_targets`, and `zig_build_options` read
  `zig build --print-configuration` when the project's Zig supports it, with
  the `build.zig` text scan as fallback.
- CI pins ZLS 0.17.0 and 0.16.1 and runs a support-window conformance lane.
- The JSON-RPC serializer escapes every string it writes.

### Vendored protocol module

- The subset of `mcp.zig` 0.0.5 that zigars uses is vendored under
  `src/adapters/mcp/protocol/` as the `mcp` module (MIT notice kept), so
  `build.zig.zon` has no dependencies and the Zig 0.17 port is not blocked
  by the upstream build script. Wire bytes are unchanged.

### Tool surface and metadata

- Tool merges, each with a selector argument that the result echoes:
  `zig_imports` (`mode`), `zig_decl_summary` (`engine`, `public_only`),
  `zig_test_discover` (`engine`), `zig_test_select` and `zigars_impact`
  (`mode`), `zig_api_check` (`mode`), `zig_semantic_index_build`
  (`refresh`, `engine`), `zig_zlint` and `zig_zwanzig` (`format`),
  `zigars_validation_history` (`view`), `zig_panic_trace_analyze` (`mode`),
  `zig_std_item` and `zig_lang_ref_search` (`mode`),
  `zigars_setup_guidance` and `zigars_agent_guide` (`topic`),
  `zigars_capabilities` and `zigars_metrics` (`view`), `zigars_next_action`
  (`mode`), `zigars_project_profile` (`mode`), `zigars_job_start`
  (`include_events`), and more; see
  [docs/tool-migration.md](docs/tool-migration.md).
- Removed stubs that never returned real data: `zig_code_action_batch` and
  the `zig_pkg_*` registry tools. `zig_code_action_apply` is renamed
  `zig_code_action_preview` because it never wrote source.
- Every tool has a human-readable `title`, and every argument a real
  description with enums, defaults, and bounds where they apply;
  `tools/list` publishes the full JSON Schema the manifest builds.
- Annotations are derived from risk metadata: `openWorldHint` is set for
  tools that run project code, caller commands, or network fetches; ZLS read
  requests are read-only and non-destructive; session-state tools are not
  destructive; idempotency is declared per tool.

### Protocol hygiene

- `notifications/progress` during long command-backed tool calls over stdio
  (and over HTTP on SSE responses, see below) when the call carries a
  `progressToken` (about every 2 s, with the command
  and its output line counts).
- Capabilities match behavior: `logging` is real
  (`notifications/message` at or above `logging/setLevel`), and
  `resources/subscribe` covers `zigars://jobs`, `zigars://run/events`, and
  `zigars://metrics`. Over HTTP both travel on SSE streams (see "Streamable
  HTTP streams and live cancellation" below).
- `zigars_patch_session_apply` asks a 2025-era client that declared
  elicitation to confirm: the confirmation request was built but never
  reached the client, because the editing context did not carry the
  protocol client. Over HTTP the request rides the call's SSE response; a
  call answered with a single JSON body has no stream for server-to-client
  requests, so there elicitation counts as unsupported whatever the session
  declared and an `apply=true` call takes the apply-gated path instead of
  failing closed on an `elicitation/create` that could never be delivered.
- Vendor data lives in `_meta`; patch-session elicitations use form mode;
  `serverInfo` carries an icon; the `initialize` instructions cover first
  calls, profiles, tool search, apply gating, evidence labels, and supported
  toolchains.
- Read-only tool calls start on one of two side workers instead of waiting
  behind a running command-backed call.
- Server log lines on stderr are appended when stderr is a regular file (a
  host that redirects it to a log); each line used to overwrite the ones
  before it.

### MCP 2026-07-28 next to 2025-11-25

- One stdio process serves both protocol eras. A request that carries
  `_meta["io.modelcontextprotocol/protocolVersion"]` needs no `initialize`:
  its version is checked per request (an unknown one, or a 2025-era one sent
  this way, gets `UnsupportedProtocolVersionError` -32022 listing every
  supported version), its required `clientCapabilities` and optional
  `clientInfo`/`logLevel` are validated (-32602 when missing or malformed),
  and they apply to that request only. `initialize` and requests without that
  key keep the 2025-11-25 behavior unchanged.
- `server/discover` returns the supported versions (2026-07-28 first), the
  capabilities a 2026-07-28 request gets (tools, resources with `subscribe`
  where streams deliver updates, prompts, completions, `extensions: {}`), the
  instructions, and the trust manifest link.
- `subscriptions/listen` opens a stream (stdio, and HTTP as an SSE
  response): the server acknowledges with
  `notifications/subscriptions/acknowledged` and the honored filter, then
  sends `notifications/resources/updated` for the requested runtime
  resources (`zigars://jobs`, `zigars://run/events`, `zigars://metrics`)
  after the tool calls that change them, tagged with
  `_meta["io.modelcontextprotocol/subscriptionId"]`. List-change types are
  never acknowledged because the lists cannot change. A stream blocks no
  other request; `notifications/cancelled` closes it without a response, and
  shutdown answers every open stream with the graceful-closure result.
- Log messages for 2026-07-28 requests are per request: a request with
  `_meta["io.modelcontextprotocol/logLevel"]` receives the runtime log lines
  produced while it is handled, at or above that level and before its
  response; a request without it never receives `notifications/message`, and
  a modern request never feeds the 2025-era session's `logging/setLevel`
  stream. `server/discover` advertises `logging` where these are delivered.
- The `io.modelcontextprotocol/tasks` extension is not implemented: no
  extension is advertised and `tasks/*` stays method-not-found for
  2026-07-28 requests. Long-running commands remain tool calls with progress
  and cancellation, plus the `zigars_job_*` tools; 2025-era sessions keep the
  experimental `tasks/*` methods.
- Multi round-trip requests: a 2026-07-28 `zigars_patch_session_apply`
  with `apply=true` from a client that declares form elicitation is answered
  with `{"resultType":"input_required","inputRequests":{"confirm_apply":
  {"method":"elicitation/create",...}},"requestState":...}` and writes
  nothing; the retry with `inputResponses.confirm_apply` (`accept` with
  `confirm: true`) and the echoed `requestState` applies the patch.
  `requestState` is HMAC-SHA256-protected under a per-process random key and
  binds the tool, the session id, edited files and content digests, expected
  preimages, and a 10-minute expiry; altered, expired, foreign, or
  argument-mismatched state is -32602, and answers sent without valid state
  are ignored. A request without form elicitation keeps the apply-gated
  path.
- W3C trace context in request `_meta` (either era): a valid `traceparent`
  makes the request join the caller's trace. Its `dev.zigars/correlation`
  carries the caller's trace id, the caller's span as `parent_span_id`, a
  random span id, and the new `trace_source: "traceparent"` (otherwise
  `"zigars"`), and commands the call spawns get `TRACEPARENT` (this request's
  span as parent) and the request's `tracestate` as `TRACESTATE`, replacing
  any inherited values. Malformed values are ignored as W3C Trace Context
  asks: a bad `traceparent` voids its `tracestate`, a bad `tracestate` alone
  is dropped. `baggage` is validated and passed to no process.
- 2026-07-28 results carry `resultType: "complete"` and
  `_meta["io.modelcontextprotocol/serverInfo"]`; `tools/list` drops
  `execution`; `tools/list`, `prompts/list`, and `resources/templates/list`
  are public for an hour, `resources/list` private for an hour, and
  `resources/read` private and immediately stale except the tool catalog
  resources.
- `ping`, `logging/setLevel`, `resources/subscribe`,
  `resources/unsubscribe`, and `tasks/*` are method-not-found for 2026-07-28
  requests and unchanged for 2025-era sessions; a 2026-07-28 request never
  gets a server-to-client request (elicitation arrives as an
  `input_required` result instead).
- The HTTP transport serves 2026-07-28 requests without a session (a sent
  `Mcp-Session-Id` is ignored, none is minted or echoed) under the
  Streamable HTTP request-metadata rules: `MCP-Protocol-Version` must equal
  the `_meta` version, `Mcp-Method` the body method, and `Mcp-Name` the
  `params.name` (`tools/call`, `prompts/get`) or `params.uri`
  (`resources/read`), plain or `=?base64?...?=`; a missing, repeated,
  malformed, or mismatched header is 400 with `HeaderMismatch` -32020 and
  the request id. Unsupported versions and malformed envelopes are 400 and
  methods 2026-07-28 does not serve are 404, each with its modern JSON-RPC
  error, so dual-era clients detect the server on their first request;
  handler errors stay in-band with 200. A 2026-07-28 notification needs no
  standard headers and gets 202, or 400 with an id-less -32022 when it
  names an unsupported version. 2025-era `initialize` sessions are
  unchanged.

### Streamable HTTP streams and live cancellation

- A `tools/call` whose `Accept` lists `text/event-stream` is answered with
  an SSE stream that carries the call's `notifications/progress` (with a
  progress token, about every 2 s while a command runs), its
  `notifications/message` log lines (a 2025-era session's
  `logging/setLevel`, or a 2026-07-28 request's `logLevel`), and, for a
  2025-era session that declared elicitation, `elicitation/create` (its
  answer comes back on a separate POST in the same session), then the
  response, which ends the stream. Events carry no ids and streams are not
  resumable. Every other request, and every client that does not list
  `text/event-stream`, gets one JSON body as before.
- A 2025-era session can open one standalone GET stream (406 without
  `Accept: text/event-stream`, 409 for a second one). It carries
  `notifications/resources/updated` for the session's subscriptions and the
  session's log lines from background threads (ZLS) and from calls answered
  with JSON. The HTTP `initialize` now advertises `logging` and
  `resources.subscribe`; `server/discover` reports them for 2026-07-28
  clients.
- `subscriptions/listen` is served over HTTP for 2026-07-28 clients as a
  long-lived SSE response with the acknowledgment and tagged resource
  updates; closing the stream ends the subscription, and shutdown sends the
  graceful-closure result on it.
- HTTP tool calls get a live cancellation token. The dispatch lock is
  released around every cooperative blocking wait (subprocesses, client
  round trips, ZLS waits that use the token's blocking hooks), so `ping`,
  list, read, and cancel requests and read-only tool calls are answered
  while a command-backed call runs; other tool calls and `shutdown` take
  turns in arrival order, as over stdio. `notifications/cancelled` from a
  session stops its running call (and the call's process tree) or drops it
  while it waits for its turn; a 2026-07-28 call answered with an SSE
  stream is cancelled when the client closes the stream, while a 2025-era
  call keeps running, as each revision asks. `DELETE` cancels the session's
  calls and closes its GET stream.
- Limits: 16 long-lived (GET and listen) streams, one GET stream and eight
  SSE replies per session, 256 KiB of queued messages per stream (a GET or
  listen client that falls behind is dropped; a reply drops notifications
  but never its response), the 30 s write deadline on every SSE write, and
  an SSE comment after 15 s of silence on long-lived streams. A closed
  connection is noticed within about 100 ms on Linux, macOS, and the BSDs
  (also a half-close after the request), elsewhere at the next write. A
  stream is never written while a server lock is held, so a slow client
  cannot stall other requests.
- The official conformance runner now also runs `logging-set-level`,
  `resources-subscribe`, and `resources-unsubscribe`; the HTTP smoke checks a
  streamed `zig_test` call with progress.
- Fixed: a command event in the observability rings kept a borrowed pointer
  to the command's argv, which the runner frees when the command ends, so
  `zigars_metrics` could read freed memory (and crash a Debug build) after
  any command ran. Command titles and executables are now stored in the
  observability state.

### Startup flags, ZLS waits, suggested commands, and build events

- Every server flag that takes a value also accepts `--flag=value`
  (`--workspace=/path`, `--profile=full`, `--backend-path=zvm=/opt/zvm`), so
  MCP Registry clients that render `server.json` named arguments in that
  form start zigars instead of exiting with `UnknownArgument`. Only the first
  `=` splits, and `--flag=` fails like `--flag ""`. Flags without a value
  (`--inherit-env`, `--allow-broad-workspace`, `--http-no-auth`) reject
  `=value` with the new `UnexpectedFlagValue` error and a hint; `zigars cli`
  does the same for `--json=...` and `--inherit-env=...`. The npm shim
  recognizes both spellings when deciding whether to add
  `--transport stdio`.
- `resources/read`, `tasks/*`, and read-only tool calls no longer wait for a
  ZLS-bound `tools/call`, over stdio or HTTP: the ZLS client sends each
  request and waits for its answer inside the call's blocking section, so the
  stdio dispatcher releases its runtime lock (and an HTTP call its dispatch
  lock) while ZLS works, as it already did for subprocesses. Session start and restart, document sync, and result shaping
  stay under the lock; a manifest invariant keeps every tool that can sync or
  query ZLS cancellable, so no two of them overlap.
- Suggested commands quote workspace paths and names. `zig test`,
  `zig ast-check`, and `zig fmt --check` suggestions, `zig build <step>`
  commands (including `zig_target_matrix_plan` targets), `--test-filter` values,
  rerun and next commands built from an executed argv, profiler capture
  commands, and flash commands write each caller- or checkout-derived word as
  one POSIX shell word through `src/domain/shell_words.zig`; words that need
  no quoting are unchanged. A path starting with `-` gets a `./` prefix, and a
  build step whose name starts with `-` gets no command (its `command` is
  `null`, or it is left out of command lists) because `zig build` would read
  it as an option. `next_zigars_command` for `zig_flamegraph` JSON-escapes its
  paths.
- `zig_build_events` with `command: "build"` and step names in `args` builds a
  Zig 0.17+ project over the build server protocol (`zig build --listen=-`):
  `parsing_basis: "build_protocol"`, one `build_step` event per finished step,
  compile errors decoded from error bundles (path, line, column, source line,
  notes, reference trace), `diagnostics_text`, and a `build_protocol` object
  with the steps, their generated files, and the configuration path. A
  `build.zig` that does not compile is answered from the configuration
  failure. A call with a `progressToken` gets one `notifications/progress`
  per finished step with `total` set to the step closure (over HTTP, on the
  call's SSE response). Zig 0.16, unknown versions, other flags in `args`, unknown steps,
  another handshake version, a changed configuration, a build runner that
  stops early, and a step that fails without an error bundle (a failing test)
  keep stderr parsing, and
  `build_protocol.status`/`reason_code` say why. `zig_test_events` is
  unchanged. New pieces: the pure decoder `src/domain/zig/build_protocol.zig`
  (pinned by byte captures of Zig 0.17.1 sessions) and the
  `InteractiveProcess` port with `src/infra/process/interactive.zig`.

### Code structure

- Every non-test Zig source above about 1,800 lines is split into focused
  modules with no behavior change: `tools/list`, `initialize`, resources,
  templates, and prompts are byte-identical for every profile.
  `src/adapters/mcp/server.zig` (2,252 to 1,150 lines) keeps the server
  state, registration, the message loop, and routing; its method handlers
  live under `src/adapters/mcp/server/` (`lifecycle`, `registry_requests`,
  `tool_call`, `request_context`, `cancellation_notice`, `audit`). The
  static-analysis adapter moves result shaping to
  `static_analysis_results.zig`; the environment, diagnostics, validation,
  performance, and release workflows move their internals to
  `workflows/internals.zig` (validation also to `workflows/types.zig`);
  `docs_index` splits into `text`, `langref`, `std_source`, and
  `provenance`; the architecture guard into `policy`, `classify`, and
  `module_graph`; and the static-analysis project values move compiler
  insights to `project_values/compiler_insights.zig`.

### Distribution and CI

- npm shim: bounded download deadlines (`ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS`),
  the Windows system `tar.exe` by absolute path, signal forwarding to the
  server, and the full set of value-taking flags.
- MCP Registry `server.json` for the npm launcher (not yet published).
- Release workflow split into read-only build, attest, release, and publish
  jobs, with an SPDX SBOM, attestations for every archive, bundle, checksum
  file, and the SBOM, and npm trusted publishing via OIDC.
- The skills package's Claude Code plugin and Gemini CLI extension start the
  zigars MCP server for the open project with the `core` profile.
- Dependabot, CodeQL, and OpenSSF Scorecard workflows; unpersisted checkout
  credentials everywhere; an expanded `SECURITY.md`.
- New private `packages/@zigars/contract-tests`: MCP SDK contract checks
  (default and full `tools/list`, every `outputSchema` tool, liveness during
  a slow build, cancellation, leak-free resource reads, resource templates,
  and the SDK v2 client) and the official conformance scenarios against one
  HTTP server, run in CI.

## 0.2.0 - 2026-05-19

Adoption hardening release focused on safer defaults, clearer tool contracts,
and more reliable docs discovery.

- Enforced the realpath workspace boundary by default for inputs, outputs,
  cache paths, and symlink targets that escape the workspace.
- Hardened ZLS document lifecycle handling, edit-base synchronization, and tool
  risk metadata for state-mutating LSP requests.
- Refactored `zig_lang_ref_search` to search real language-reference sources
  when present and fall back to a bundled language-reference section index
  instead of scanning Zig docs implementation files.
- Added agent-client setup guidance and discovery profiles for Codex, Claude,
  Gemini CLI, and Hermes-style wrappers.
- Added a backend setup catalog for Zig, ZLS, zwanzig, zflame, and diff-folded
  installation and verification guidance.
- Scoped schema hints by owning tool, strengthened structured error payloads for
  resources and helper CLI failures, and added release-check guards for those
  contracts.
- Split more line-budget hotspots into focused modules to keep tool handlers,
  release helpers, LSP tests, and static-analysis scanners maintainable.

## 0.1.0 - 2026-05-17

Initial `0.1.0` package baseline.

- Zig 0.16.0 executable MCP server using stdio transport.
- Workspace-sandboxed command tools for Zig version/env/targets/build/test/check
  and translate-c.
- Formatting tools with preview-by-default behavior and `apply=true` write
  gating.
- Long-lived ZLS session for diagnostics, hover, definition, references,
  completion, signature help, symbols, code actions, rename, and in-memory
  document sync.
- Local Zig builtin, stdlib, and language-reference lookup helpers.
- Heuristic static-analysis tools for imports, declarations, allocations, error
  sets, public API, build graph, file ownership, import resolution, and test
  discovery.
- Optional zwanzig integration for linting, SARIF, rule listing, and analysis
  graph output.
- Optional zflame integration for profiler-output conversion and flamegraph
  diffs.
- CI/test artifact helpers for annotations, JUnit XML, and Zig version matrix
  checks.
- First-class release packaging through `zig build dist`, release-asset smoke
  checks, SHA-256 checksums, and GitHub provenance attestations.
- Compact capability/tool-index surface for MCP tool discovery.
- `mcp.zig` 0.0.4 URL dependency with HTTP transport enabled.
- `zigars_schema` and `zigars_doctor` discovery/health surfaces.
- Package version sourced from `build.zig.zon` for CLI, MCP server metadata,
  release checks, generated catalogs, and CI smoke tests.
- Optional `--strict-workspace` realpath checks and dedicated
  `--zls-timeout-ms`.
- Typed tool metadata with centralized argument validation and structured
  `argument_error` results.
- Generated tool-index documentation, reusable HTTP smoke fixtures, release
  check script, example MCP client configs, and a security-readiness checklist.
- Stdio fixture integration checks for formatting, zwanzig, zflame, and
  diff-folded flows plus coverage summaries with optional kcov artifacts.
- Toolchain resolver, compile-error indexing, changed-file check planning,
  dependency/build-option inspection, target matrix planning, test-failure
  triage, cached workspace symbol indexing, package/cache doctor, and generic
  patch preview support.
- Hardened strict workspace output canonicalization, LSP request timeout cleanup,
  unsaved document replay after ZLS restart, flamegraph diff intermediates, and
  heuristic analysis completeness metadata.
