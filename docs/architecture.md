# Architecture Notes

Zigars is intentionally a deterministic workbench, not an advice or
code-generation server. The implementation is split around boundaries that keep
that contract auditable.

Entrypoints and composition:

- `src/main.zig` delegates process startup to `src/bootstrap/runtime.zig`.
- The source root contains only `src/main.zig` and `src/root.zig`.
- Public imports should go through package owners such as `src/app`,
  `src/domain`, `src/infra`, `src/manifest`, `src/adapters`, and
  `src/bootstrap`.
- `src/bootstrap/runtime_state.zig` owns process composition state such as
  workspace config, counters, backend probes, and infra-owned cache/session state
  handles.
- Runtime job, event, subscription, and workspace-root rings live in
  `src/infra/runtime_ux/state.zig` and are intentionally bounded and
  process-local. The root ring holds the roots `zigars_roots_sync` records;
  zigars does not request MCP client roots.

MCP adapter boundary:

- `src/adapters/mcp/server.zig` is zigars' first-party MCP server adapter.
  zigars imports protocol types, JSON-RPC helpers, content/resource/prompt types,
  and transport primitives from the vendored `mcp` module, but zigars owns
  server-side request routing and the result-lifetime boundary for
  `tools/call`, `resources/read`, and `prompts/get`. `server.zig` keeps the
  `Server` state, registration, routing, and outbound sends; method handlers
  live under `src/adapters/mcp/server/` (`lifecycle.zig`,
  `registry_requests.zig`, `tool_call.zig`, `cancellation_notice.zig`, and the
  protocol extensions next to them).
- `src/adapters/mcp/protocol/` is the vendored `mcp` module: the subset of
  `mcp.zig` 0.0.5 that zigars uses (MIT; see `NOTICE.md`). `build.zig` wires it
  as the named module `mcp`, so adapter code keeps `@import("mcp")`; it is a
  separate module, so no other `src/` file may import its files by relative
  path. It holds types, the JSON-RPC serializer, and the stdio transport, and
  never routes requests.
- `src/adapters/mcp/registration.zig`, `registry.zig`, and `handlers.zig` wire
  MCP tools from the typed manifest through bootstrap-supplied runtime ports.
- `src/adapters/mcp/tools/*.zig` groups MCP projections by workflow area.
  Application behavior belongs under `src/app/usecases/**`; root-level tool
  modules and direct root implementation aliases must stay absent.
- `src/adapters/mcp/handler_refs.zig` maps each manifest tool id to its
  adapter module and exported handler name (`handlerFor`), and
  `src/adapters/mcp/handlers.zig` resolves those references to functions by
  handler module namespace.
- `src/adapters/mcp/registry.zig` adapts typed metadata to MCP tools and
  validates JSON arguments before handlers run. `src/adapters/mcp/schema.zig`
  owns the transport-specific projection from manifest schema metadata to MCP
  input schemas.
- `src/adapters/mcp/result.zig` centralizes structured JSON result serialization
  for MCP tool responses and deep-clones structured content into the request
  allocator.

Manifest and catalog:

- `src/manifest/mod.zig` is the typed tool manifest owner. It derives ids,
  tables, and lookup helpers from focused manifest modules:
  `src/manifest/types.zig` defines the schema vocabulary, the modules under
  `src/manifest/definitions/` hold the tool definitions per group,
  `src/manifest/all_definitions.zig` flattens the base modules in stable
  `ToolId` order, `src/manifest/definitions.zig` appends the extension
  modules, `src/manifest/groups.zig` owns group keyword metadata, and
  `src/manifest/profiles.zig` decides which groups each `--profile`
  registers.
- Together these manifest files hold names, descriptions, argument schemas,
  grouping, discovery keywords, planning policies, the `read_only`
  declaration, and risk metadata. `src/manifest/annotations.zig` derives the
  MCP annotations from them; handler mapping lives in the adapter
  (`handler_refs.zig`).
- `src/manifest/tool_catalog_render.zig` renders the public tool catalog by
  projecting static manifest metadata, domain-owned backend setup metadata, and
  domain-owned static-analysis contracts. `src/infra/runtime_ux/catalog.zig` is
  only the concrete `ToolCatalog` port wrapper.

Analysis and backend boundaries:

- `src/app/usecases/static_analysis/source_summary.zig` contains source-text
  summaries, and `src/app/usecases/static_analysis/workspace_scans.zig` contains
  port-backed workspace scans.
- `src/domain/zig/static_analysis_contracts.zig` owns the shared confidence
  vocabulary, limitations, and verification guidance for static-analysis tools.
- `src/infra/zls/*` owns the ZLS session boundary.
  `src/infra/zls/client.zig` owns request/response correlation, pipe lifecycle,
  shutdown, and reader threads. `src/infra/zls/diagnostics_cache.zig` owns
  diagnostics retention, bounded eviction, snapshot ordering, and cache counters.
- Document-state locks should protect state transitions only; file I/O and LSP
  sends should run outside the mutex. Unsaved document content is retained in
  process memory so ZLS restarts reopen the same buffer content clients sent.

Build helpers:

- `tools/zigars_tools.zig` is the pure-Zig helper executable used by build
  steps. Shared helper concerns are grouped under `tools/common`,
  `tools/coverage`, `tools/integration`, `tools/release`, and `tools/quality`.

The architecture guard is strict by default: its exception allowlist must remain
empty. New boundary pressure should be resolved by adding app ports, bootstrap
composition, or infra-owned state rather than by adding temporary guard
exceptions.

## Enforced Hexagonal Rules

The authoritative rule implementations are `tools/quality/architecture_guard.zig`
with its rule ids, layers, and policy tables in
`tools/quality/architecture_guard/policy.zig`, path and import classification
in `architecture_guard/classify.zig`, and import resolution and cycle detection
in `architecture_guard/module_graph.zig`; `tools/quality/hex_arch_inventory.zig`;
and the build wiring in `build.zig`. This section describes the contract those
tools enforce.

| Area | Rule |
|---|---|
| `src/domain/**` | Pure domain code may import only `std` and other domain modules. It must not import MCP, app, adapters, infra, bootstrap, manifest, broad runtime state, retired handler facades, or concrete effect modules. |
| `src/app/**` | App code owns typed requests, results, errors, use cases, context, and ports. It may import `std`, domain, and app modules. Effects must be expressed through app ports, not concrete process, workspace, artifact, ZLS, backend, clock, ID, or observability implementations. |
| `src/adapters/mcp/**` | MCP adapters own JSON argument mapping, schema projection, public result rendering, and structured public error mapping. Production adapter code may depend on MCP, app/domain values, manifest metadata, and adapter-local modules; it must not import infra, bootstrap, broad runtime, retired handler facades, or concrete effects. |
| Other `src/adapters/**` (such as `src/adapters/cli`) | Non-MCP adapters depend on app use cases and domain types. Production code must not import infra, bootstrap, the MCP adapter, MCP contracts, broad runtime, retired handler facades, or concrete effect modules (`adapter_other_import_wall`). |
| `src/infra/**` | Infra implements app ports using concrete effects. It may depend on app port contracts and domain values, but not MCP, adapters, bootstrap composition, manifest dispatch, public MCP result renderers, or handler modules. |
| `src/bootstrap/**` | Bootstrap is the composition root. It may wire adapters, infra, runtime state, and registration, but reusable policy belongs in app/domain code. |
| `src/manifest/**` | Manifest code is metadata-only: tool definitions, schema vocabulary, groups, risk flags, planning metadata, and invariants. It must not import runtime `App`, handlers, adapters, infra, bootstrap, MCP `ToolResult`, or app use cases. |
| `src/testing/fakes/**` | Fakes are the sanctioned deterministic app-port implementations for use-case tests. They may import app port contracts and domain types, but not MCP, adapters, infra, runtime, retired handlers, or concrete effects. |

Import walls are normalized before checking, including `@import("zigars").<name>`
aliases. Production target-layer code must not import `src/testing/**`.
App-layer tests may use `src/testing/fakes/**`; integration scenarios do not
belong in the fake-port layer.

Effect rules are equally important as import rules. Domain code must be pure.
App use cases may orchestrate command execution, workspace access, artifact
persistence, ZLS/LSP work, backend probing, observability, time, and IDs only
through ports in app context. MCP adapters must call typed app/domain behavior
instead of reaching through `context.workspace_store`, command runners, backend
probes, artifact stores, ZLS gateways, or observability state directly. Infra may
perform concrete effects only as a named port implementation assembled by
bootstrap.

`src/root.zig` is a package-owner aggregator. The source root may contain only
`src/main.zig` and `src/root.zig`, and the public root may expose only these
package-owner aliases: `adapters`, `app`, `bootstrap`, `domain`, `infra`, and
`manifest`. New public imports should go through those owners instead of adding
root-level implementation aliases.

Retired path and surface bans keep migrated behavior from reappearing in old
locations. `architecture_guard` fails closed on retired root files, retired
prefixes such as `src/tools/**`, `src/tool_manifest/**`, `src/mcp_server/**`,
`src/lsp/**`, `src/state/**`, and public compatibility terminology in
production target-layer code. `hex-architecture-inventory` adds a narrow
inventory check for root files, retired `src/tools` imports outside the MCP
adapter transition surface, and adapter imports of retired root handler names.

The architecture guard allowlist is intentionally empty. If a future exception
is unavoidable, it must be exact-path and exact-pattern scoped, name the rule
ID, owner task, reason, retirement condition, and verification command. Broad
directory allowlists and new app/domain exceptions are not acceptable; prefer a
port, typed app boundary, bootstrap wiring, or infra wrapper instead.

Run the architecture gates directly when changing layer boundaries:

```sh
zig build architecture-guard
zig build hex-architecture-inventory
```

Both commands are part of `zig build release-check`.

## Tool Registry Rules

When adding or changing a tool:

1. Add or update the tool's definition in its group module under
   `src/manifest/definitions/` (for example `definitions/agent.zig`). A tool
   in a base module is also aliased in `src/manifest/all_definitions.zig`;
   the extension modules (`phase6`, `performance`, `diagnostics`, `adoption`,
   `meta`) are listed whole in `src/manifest/definitions.zig`. Append rather
   than reorder: declaration order fixes the `ToolId` values. The definition
   names the schema, group, planning policy, `read_only` declaration, and
   risk flags. Choose the group with its profile in mind:
   `src/manifest/profiles.zig` lists the groups `core` and `standard`
   register, and every other group is `full`-only. Add or update group-level
   discovery keywords in `src/manifest/groups.zig` only when the tool
   introduces a new searchable intent, and keep
   `src/manifest/tool_catalog.json` in sync: its `common_intents` may prefer
   only registered tool ids, so update them when a tool is renamed or removed
   and add one when the tool answers a new common request.
2. Map the tool id to its adapter module and exported handler name in
   `handlerFor` (`src/adapters/mcp/handler_refs.zig`). Add application
   behavior under `src/app/usecases/**` and expose it through the appropriate
   `src/adapters/mcp/tools/*.zig` module. Only add a `HandlerModule` value and
   a namespace in `src/adapters/mcp/handlers.zig` when introducing a new
   handler module, not for routine tool additions.
3. Regenerate docs with `zig build tool-index`.
4. Add focused tests for argument validation, risk metadata, and any parsing or
   workspace-safety behavior.

Argument schemas are part of the public client contract. When a field needs an
enum, default, range, path hint, or special argument note, attach that hint to the
owning schema instead of relying on a global field-name convention. A future tool
can reuse a field name such as `mode`, `command`, or `format` without inheriting
another tool's valid values.

Manifest review checklist:

- Tool names, descriptions, schemas, annotations, risk, and plan policy are
  public/client-visible contract.
- Free-form `args` fields must disclose backend, project-code, or user-command
  execution risk.
- `output` fields must disclose workspace artifact writes.
- Apply-gated mutations must advertise `writes_require_apply` and
  `preview_by_default`.
- Schema hints must target declared fields and match the field JSON type.
- Reused field names such as `before`, `after`, `mode`, and `format` need
  tool-local hints when the default meaning is not exact.

Tool handlers must not return bare expected failures. Validation, workspace-path
rejections, optional backend failures, parsing failures, write failures, and
known unsupported operations should return structured `argument_error`,
`workspace_path_error`, `backend_error`, or `tool_error` payloads through the
shared helpers. A call the client cancelled is not a backend or tool failure:
it returns a `cancelled` payload (`kind` and `error_kind` `"cancelled"`) and,
for ZLS tools, no fallback result. `zig build release-check` scans the public handler modules for
raw `InvalidArguments`, `ExecutionFailed`, `ResourceNotFound`, and unchecked
`splitToolArgs` propagation so new tools keep the same error contract.

`read_only` in a tool definition is a coarse manifest declaration, not the
MCP annotation: `zig_build`, `zig_test`, `zigars_validate_patch`, and the
failure-triage tools declare it although they execute project code and create
normal build artifacts. The MCP `readOnlyHint` is derived from `read_only` and
the risk flags (`src/manifest/annotations.zig`): a tool that writes, runs
project code or a user command, changes session or explicit LSP document
state, or spawns a backend process per call is not advertised read-only (ZLS
read requests are the one exception to the backend rule), so those tools and
`zig_profile_run` advertise `readOnlyHint: false`.
Use `riskFor` for finer-grained trust decisions. Apply-gated tools advertise
`writes_require_apply` and `preview_by_default` so clients can distinguish
preview workflows from default mutations.

## MCP Adapter Boundary

The build has no package dependencies. The `mcp` module is the vendored subset
of `mcp.zig` 0.0.5 under `src/adapters/mcp/protocol/`; there is no patched MCP
server in the build graph. The first-party adapter in
`src/adapters/mcp/server.zig` keeps zigars' supported MCP surface explicit:
`initialize`, `server/discover`, `ping`, tools, resources, resource
subscriptions, prompts, completion requests, tasks, logging level, stdio
transport, and loopback HTTP transport.

The task methods are backed by retained zigars runtime jobs. `tasks/list`,
`tasks/get`, `tasks/result`, and `tasks/cancel` expose the same bounded
process-local state returned by `zigars_job_start` and the job result tools. Runtime jobs record wall-clock creation and update times, so
task `createdAt`/`lastUpdatedAt` are RFC 3339 UTC timestamps. The `tasks`
capability advertises `list` and `cancel` only; task-augmented `tools/call` is
not claimed because no tool declares `execution.taskSupport`.

These experimental methods stay for 2025-era sessions only. MCP 2026-07-28
moved tasks into the `io.modelcontextprotocol/tasks` extension (Beta):
server-chosen task handles for `tools/call`, `tasks/get` polling, input through
`tasks/update`, and no `tasks/list`. zigars does not implement it, so
`server/discover` lists no extension and every `tasks/*` method is
method-not-found for a 2026-07-28 request. Long-running work stays explicit
tools in both eras: a command-backed `tools/call` runs on the tool worker,
reports `notifications/progress` when the request carries a progress token,
and stops on `notifications/cancelled`; `zigars_job_start` additionally keeps
the command's result under a job id that `zigars_job_status` and
`zigars_job_result` read later. Supporting the extension would mean answering
those calls with a `CreateTaskResult`, running them detached from their
request, and keeping each full `CallToolResult` for `tasks/get`, a change to
the dispatcher's one-call-per-worker model that is not worth making until the
extension is stable and clients ship it.

Every advertised capability is one the server honors on that transport
(`server/delivery.zig`). Registries are fixed at startup, so every
`listChanged` is `false` and no `*/list_changed` notification exists. Over
stdio, `logging` is real: bootstrap gives every copy of the runtime logger a
shared `logging.Forwarder` and attaches the server to it, so ZLS and
document-sync log lines from any thread become `notifications/message` once the
handshake completes, filtered by `logging/setLevel`. `Server.forwardLog` builds
the frame in a stack buffer and writes it under the send mutex only while
forwarding is on; the message loop turns forwarding off under the same mutex
before its allocators go away. A 2026-07-28 request has no session level:
`Server.logRoute` sends a line logged on the thread handling a modern request
to that request only, and only when it carried
`_meta["io.modelcontextprotocol/logLevel"]`, the line meets that level, and
the response is not yet written (`ActiveRequest.responded`). Such a thread
never feeds the legacy session, so a modern request without the key gets no
`notifications/message` at all; lines from other threads (ZLS readers, legacy
requests) still go to the legacy session only. `server/discover` reports
`logging` where these messages can be delivered. Resource subscriptions
(`src/adapters/mcp/server/resource_subscriptions.zig`) cover the resources
`src/adapters/mcp/resources.zig` marks subscribable
(`subscribable_resource_uris`: `zigars://jobs`, `zigars://run/events`,
`zigars://metrics`). A subscription stores a digest of the resource content;
after each `tools/call` and `tasks/cancel` the thread that handled it re-reads
the subscribed resources under the runtime lock and sends
`notifications/resources/updated` for changed digests. A subscription to a
resource zigars does not watch is acknowledged with
`_meta["dev.zigars/subscription"]` (`watched: false` and the watched URIs).
zigars does not claim a filesystem watcher. Over HTTP the same capabilities
are advertised and delivered on SSE streams (see Request Concurrency below):
`Server.sendResponse` writes to the reply channel of the calling thread's
call scope (`server/call_scope.zig`), and messages that belong to no request
reach a client through a `Channel` (the session's GET stream or a listen
stream) or the HTTP runner's fanout, which lists every session's
subscription table for the digest pass and delivers background log lines to
every session GET stream whose level admits them.

2026-07-28 clients subscribe with `subscriptions/listen`
(`src/adapters/mcp/server/listen.zig`) instead. The handler validates the
`notifications` filter, reads the baseline digests of the requested
subscribable resources under the runtime lock, writes
`notifications/subscriptions/acknowledged` with the subset it honors, and only
then registers the stream in a fixed table of 16 on the server (guarded by the
bookkeeping lock), so no update can overtake the acknowledgment. Then it
returns: an open stream holds no thread and blocks no request. The digest pass
above serves the legacy table and every stream in one read per resource, and
tags each stream's `notifications/resources/updated` with
`_meta["io.modelcontextprotocol/subscriptionId"]` (the listen request id).
`toolsListChanged`, `promptsListChanged`, and `resourcesListChanged` are never
acknowledged because the registries cannot change. `notifications/cancelled`
for the listen id frees the slot with no response; when the message loop
stops, it answers every open stream with the graceful-closure result
(`resultType: "complete"` and the subscription id in `_meta`). Over HTTP the
listen request is answered with an SSE stream that stays open: the stream's
channel is stored with the listen entry, the digest pass delivers on it, the
stream ends (with no response) when the client closes it, and shutdown sends
the closure result on it. If the listen connection unregisters its stream
before that delivery arrives, it queues the closure itself
(`listen.closureJson` through `Stream.enqueueFinal`). Only one of the two is
delivered, so a client gets exactly one closure. A call refused because
serving stopped gets its shutting-down error on its stream the same way. A
listen request that cannot be answered with a stream is refused with -32600.

The adapter serves two protocol eras on one stdio process
(`src/adapters/mcp/server/era.zig`, `server/modern.zig`). A request whose
`params._meta` carries `io.modelcontextprotocol/protocolVersion` is a
2026-07-28 (modern) request: it needs no handshake, its version and required
`_meta` fields are validated per request, and its client capabilities and
client info are recorded in the request's `ActiveRequest` slot only, never in
the session. Any other request, and always `initialize`, follows the
2025-11-25 handshake lifecycle unchanged. Modern requests reach only
`server/discover`, `subscriptions/listen`, the tool, resource, prompt, and
completion methods;
`sendResponse` stamps their results with `resultType` and
`_meta["io.modelcontextprotocol/serverInfo"]`, and the list and read handlers
add `ttlMs`/`cacheScope`. The stdio dispatcher starts a modern `tools/call` on
the tool worker without a handshake. 2026-07-28 carries no server-to-client
requests, so a protocol helper called during a modern `tools/call`
(`server/mrtr.zig`) answers from the retry's verified `inputResponses`, or
leaves a pending input request that `handleToolsCall` (`server/tool_call.zig`) sends as an
`InputRequiredResult` in place of the tool result. The call's `requestState`
(HMAC-SHA256 under a per-process random key, binding method, tool name, the
tool's salient arguments, and an expiry) is checked before the tool runs, so
the server keeps no state between the two requests. `tools/list` is in registration order, the same for
every request and every process with the same profile. The code calls the
older era `handshake` because the architecture guard reserves the
specification's word for it.

`tools/call`, `resources/read`, and `prompts/get` are the lifetime-sensitive
paths. zigars handlers may return owned `mcp.tools.ToolResult`,
`mcp.resources.ResourceContent`, or prompt message values whose slices and JSON
payloads must remain valid through response serialization. Registered tools,
resources, and prompts carry `ToolResultDeinit`, `ResourceContentDeinit`, or
`PromptMessagesDeinit` callbacks, and the adapter invokes those callbacks only
after the JSON-RPC response has been serialized and sent. Each of the three
paths hands its handler a per-request `ArenaAllocator`: resource builders and
prompt handlers assemble transient `std.json` trees (and parse source files for
`zigars://file/...` reads) that have no individual owner, so the arena reclaims
them once the response is out and repeated reads stay leak-free. The registered
deinit callbacks run against that same arena allocator, keeping each documented
cleanup contract coherent. This preserves deterministic cleanup without
carrying a patched MCP server.

The release gate scans `build.zig`, `build.zig.zon`, the vendored module's
license notice, and the adapter contract so `mcp` stays the vendored module
rather than a URL dependency, and zigars-owned cleanup hooks stay explicit.

## Request Concurrency

The stdio message loop (`src/adapters/mcp/server/dispatch.zig`) never waits on a
future client frame. Three kinds of threads cooperate:

- A reader task (`std.Io.concurrent`) is the only caller of
  `transport.receive()`. It pushes every owned frame into a mutex-guarded
  `Inbox` (`src/adapters/mcp/server/inbox.zig`) and closes it on EOF or a read
  error. On `shutdown` the loop cancels the task, which interrupts a blocked
  stdin read on POSIX and Windows.
- The dispatcher (the thread that entered the loop) pops frames, answers
  lightweight requests inline, routes `notifications/cancelled` and client
  responses, and schedules tool calls. It sleeps on the inbox event counter,
  which a new frame, EOF, a finished worker, or a released runtime lock bumps,
  so queued work starts as soon as it can.
- At most one tool worker (`std.Thread`) runs a cancellable `tools/call`
  (manifest risk `executes_user_command`, `executes_project_code`, or
  `executes_backend`). It adopts a cancellation token whose flip the dispatcher
  controls.
- While that worker runs, up to two side workers (`dispatch.max_side_workers`)
  run read-only calls: tools whose derived `readOnlyHint` is true and that are
  not cancellable, so they write nothing, run no command, project code, or
  backend (ZLS included), and leave ZLS document state alone. ZLS read tools
  are `readOnlyHint: true` but cancellable, so they never run on a side
  worker.

Scheduling rules while a worker runs:

| Request | Handling |
|---|---|
| `ping`, `tools/list`, `resources/list`, `resources/templates/list`, `prompts/list`, `prompts/get`, `completion/complete`, `logging/setLevel`, `resources/unsubscribe`, notifications | Answered immediately on the dispatcher. |
| `resources/read`, `resources/subscribe`, `subscriptions/listen`, `tasks/get`, `tasks/result`, `tasks/list`, `tasks/cancel`, and a `tools/call` of `zigars_job_cancel` | Need the runtime lock: answered immediately when it is free, otherwise parked FIFO and answered as soon as the worker releases it. A `subscriptions/listen` is acknowledged and registered; the open stream holds no thread. `zigars_job_cancel` is scheduled like `tasks/cancel` (`dispatch.runtimeControlCall`) because the job it stops is usually the running call; queued behind that call it could only arrive after the job ended. |
| `tools/call` for a read-only tool, with nothing queued and a side slot free | Started at once on a side worker. |
| Other `tools/call`, `shutdown` | Queued FIFO and started when the running calls (main and side) finish. |
| `notifications/cancelled` | Ends an open `subscriptions/listen` stream, flips the running call's token, or drops a still-queued call, without a response; a cancel that arrives after completion is recorded as `completed_late`. |
| Client responses | Routed to the worker awaiting that id (elicitation, the only server-to-client request), else cleared from pending bookkeeping. |

Tool calls that write, run commands, or talk to ZLS are serialized: the
handlers share the ZLS session and the runtime job/event rings, which are not
designed for two such calls at once. Read-only calls may overlap the main
worker because every tool handler, theirs included, runs under the runtime lock
described below, so handler code never runs on two threads at once; the
overlap is only with the main worker's blocking sections (a subprocess wait, a
ZLS request wait, or a client round trip), which touch nothing but the main
call's locals and state with its own lock. The
per-call runtime fields (`protocol_client`, `active_cancellation`,
`active_trace`) are written
by each call's handler wrapper and read only while that handler builds its
ports, all within one hold of the lock, so a side call cannot leak its token,
trace, or client into the main call. A side call starts only when nothing is queued,
so it never overtakes a call that arrived earlier, and at most two run at
once. The single client round-trip slot is first come, first served: a second
worker that needs it gets a `timeout` status naming the busy slot instead of
displacing the first.

The runtime lock (`dispatch.State.runtime_mutex`) makes the remaining overlap
safe. Tool handlers run under it, as do the `resources/read` and `tasks/*`
handlers and the subscription digest pass. A tool releases it around blocking waits that
touch only its own locals: the command runner brackets each subprocess run with
`cancellation.Token.beginBlocking`/`endBlocking`, the ZLS client brackets the
write and the wait of each request it sends with the call's token
(`LspClient.sendRequestCancellable`, used by the ZLS gateway), a build server
protocol session (`zig build --listen=-`, `src/infra/process/interactive.zig`)
brackets each write, read, and final wait, and a worker-side client round
trip releases it while waiting for the response. That is why
`resources/read`, `tasks/*`, and read-only calls are served while a `zig
build` runs or ZLS computes a hover, but wait for a CPU-bound handler and
for the parts of a ZLS call that run under the lock: session start or restart
(`initialize` included), document sync (`didOpen`/`didChange`), and shaping the
result. While a worker exists the dispatcher only `tryLock`s the runtime lock,
so it keeps routing cancellations while the worker holds it.

The ZLS wait is safe to run unlocked because of how ZLS state is shared. Inside
the section the request touches only its own pending slot, the clock, the
token, and the client's write path (`write_mutex`); it records `last_error`,
sends `$/cancelRequest`, and removes the pending slot only after `endBlocking`.
The client's reader thread already runs unlocked and guards what it shares
(the pending map, `last_error`, the diagnostics cache) with the client's own
mutexes. Everything that starts, restarts, or tears down the session, or
changes document state, runs inside a ZLS tool call that holds the runtime
lock. Those calls are cancellable (manifest risk `executes_backend`), so at
most one runs at a time and never on a side worker; what can run during the
wait reads only the per-request snapshot of the session (`status`,
`initialize_response`, the `running` flag), the diagnostics cache under its
lock (`zig_diagnostics_workspace`), or the tracked-document map under its lock
(`zig_document_status`, which never syncs, closes, or restarts).
`zig_document_close` changes document state, so it is cancellable like the
other session tools. `src/manifest/invariants_tests.zig` pins
both rules, and a dispatcher test answers a parked `resources/read` and
`tasks/list` while a real `LspClient` request waits on a scripted ZLS.

Progress rides on the same token. When the call carries
`params._meta.progressToken`, the worker installs a progress hook on its
cancellation state (`src/adapters/mcp/server/progress.zig`). The command runner
reports a `cancellation.ProgressSample` (argv, elapsed time, stdout/stderr line
and byte counts) on every poll of its subprocess, about every 50 ms, and the
hook turns at most one sample per 2 seconds into `notifications/progress`,
written by the worker thread through the send mutex while the runtime lock is
released. A build server protocol session reports one sample per
finished build step (`cancellation.StepProgress`); those pass unthrottled, with
the finished-step count as `progress` and the step closure as `total`. The hook only runs inside the handler, so no progress follows the
reply.

Other shared state has its own narrow guard: every transport write goes through
one send mutex, stderr diagnostics through a log mutex, outbound request ids,
`pending_requests`, the completed-request ring, and the worker waiter through a
short spin lock, and observability recorders through the recorder's internal
lock. While the loop runs, the reader, dispatcher, and worker allocate request
and server memory through a lock-guarded wrapper of those allocators; runtime
state keeps using the process allocator, which is itself thread-safe.

Requests handled on the dispatcher (including non-cancellable tool calls) block
it while they run, so they get no live cancellation token. When the `Io`
implementation cannot run a concurrent reader, the loop falls back to the serial
path: the loop thread reads the transport itself and runs every request inline.

HTTP mode does not use the stdio dispatcher (`src/adapters/mcp/server/http_*.zig`).
The accept loop gives each connection its own task (at most 32 at once; further
connections wait in the kernel backlog), so an idle or slow client never blocks
another. A watchdog shuts down the socket of a connection that overstays its
phase: 15 s waiting for a request head (including keep-alive idle time), 30 s
reading a body, 30 s writing a response or one SSE write, 2 s draining unread
input before close. Dispatch and an open SSE stream have no deadline. Every
request first passes the request gate in `server/http_exchange.zig`: a `Host` that is
not a loopback host, or an `Origin` other than the server's own, gets 403;
then, unless the server runs with `--http-no-auth`, a request without the
per-launch bearer token gets 401 with `WWW-Authenticate: Bearer
realm="zigars"`, and a wrong token adds `error="invalid_token"`
(`server/http_auth.zig` keeps only the token's SHA-256 digest and compares in
constant time). The
connection task handles its request: it holds one dispatch lock, which also
guards the session table, while server code runs. `initialize` mints a session
with a random `Mcp-Session-Id`, and every later message runs with that
session's `ClientLifecycle` (handshake state, client info and capabilities,
log level) swapped into the server. Sessions share the tool runtime. The table
holds 64 sessions and evicts the least recently used one that no request or
stream pins. A 2026-07-28 request runs with no session swapped in
(`server/http_modern.zig` decides this from the body `_meta` and the
`MCP-Protocol-Version` header, validates the
`MCP-Protocol-Version`/`Mcp-Method`/`Mcp-Name` headers against the body before
dispatch, and picks the reply status: 400 for header, version, and envelope
errors, 404 for methods the revision does not serve, 200 for everything
dispatched).

Each HTTP request runs as a `dispatch.Worker` on its connection thread
(`dispatch.prepareWorker`/`adopt`), so it has its own request slots, a live
cancellation token, and a progress reporter, and it installs a call scope
(`server/call_scope.zig`) naming its reply channel, its session, and blocking
hooks. `dispatch.beginBlocking`/`endBlocking`, which every cooperative wait
already goes through (the command runner's subprocess wait, a worker-side
client round trip, a ZLS request wait), run those hooks after the runtime
lock: the session's lifecycle is swapped out, its log level and handshake
state are mirrored onto its `SessionLink`, and the dispatch lock is released
until the wait ends. So `ping`, the list and read requests, cancels, and
read-only tool calls are served while a command-backed call waits on its
subprocess, as over stdio. Tool calls that are not read-only, and `shutdown`,
take turns FIFO through a tool gate (`http_runner.ToolGate`), so two such
calls never overlap; a read-only call skips the gate, which is safe because it
never opens a blocking section and so runs entirely under the dispatch lock.
`zigars_job_cancel` skips it too, for the same reason and so that, like
`tasks/cancel`, it reaches a job whose call holds the gate.
A session's `notifications/cancelled` is handled without the dispatch lock:
the session link finds the call by request id and flips its token, or drops it
while it waits at the gate; a client's answer to an `elicitation/create` is
routed to the waiting call the same way and only from the session that was
asked. A pinned session (a running call, an open GET stream) is never
evicted. DELETE closes the session's GET stream, cancels its tool calls, and
removes it; a pinned session is only marked closing and freed at the last
unpin.

A `tools/call` whose client accepts `text/event-stream`, and a 2026-07-28
`subscriptions/listen`, are answered with an SSE stream
(`server/http_stream.zig`); every other request, and every request from a
client that does not accept it, gets one JSON body through the one-shot
capture transport, as before. One session holds at most 8 POST SSE replies at
once (`max_session_post_streams`); its further requests get single JSON bodies
until one ends. A stream queues SSE events; its only writer is
the connection thread. A POST stream is written by its request thread right
after a message while that thread holds no lock (inside blocking sections,
which is where progress arrives) and otherwise when it next releases the
dispatch lock, so a slow client never stalls the lock holder; a notification
that does not fit 256 KiB of queue is dropped, the response never is. GET and
listen streams take messages from any thread through a registry (at most 16
open, one GET per session) and their connection thread writes them, with an
SSE comment after 15 s of silence; a client that lets 256 KiB pile up is
dropped. Each write runs under the watchdog's write deadline. While a stream
is open the watchdog also peeks the socket (`MSG_PEEK | MSG_DONTWAIT`, on
Linux, macOS, and the BSDs) and kills the stream when the client closed it; a
failed write does the same everywhere. A dead stream cancels its 2026-07-28
request, ends a listen subscription, and unregisters a GET stream; a 2025-era
call keeps running without output. A `shutdown` request stops the server
once its reply is written: the gate refuses waiting calls, every listen
stream gets the graceful-closure result, every stream ends once its queue is
written, and connections that are still dispatching or streaming finish their
current reply.

## Heuristic Analysis Rules

Heuristic scanners are useful for fast orientation, but they are not semantic
Zig analysis. Keep source-text heuristics isolated in static-analysis app use
cases, route workspace reads through app ports, and include fixture tests. For
actions that would modify source, prefer parser-backed, ZLS, Zig
compiler-backed, or optional zwanzig-backed evidence. Static-analysis results
should include `analysis_kind`,
`capability_tier`, `confidence`, `confidence_class`, `source_coverage`,
`limitations`, `verify_with`, `recommended_cross_check`, and skipped-file counts
when unreadable files are omitted. Workspace scans also report their coverage
(`scan_limit`, `scan_truncated`, `unreadable_dir_count`): a result limit must
not shrink the file scan, and an unreadable directory is skipped and counted
rather than failing the scan. The release hygiene check fails when a
static-analysis product tool is missing a tiered contract or when a
source-analysis tool stops being source-read-only.
