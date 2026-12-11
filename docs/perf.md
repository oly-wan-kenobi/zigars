# Runtime Observability And Audit

zigars keeps runtime observability process-local by default. Metrics reset when
the server restarts, and full request history is not retained unless opt-in
audit logging is enabled.

## Audit JSONL

Audit logging is off by default. Enable it with a workspace-scoped output path:

```sh
zigars --workspace /path/to/project --audit-log .zigars-cache/audit.jsonl
```

Enabled audit logging defaults to `metadata` mode. Metadata records JSONL events
for inbound and outbound MCP messages with method, request id, correlation
metadata, payload size, and payload SHA-256. It does not write raw payload text.

`--audit-log-mode redacted` parses JSON payloads and masks secret-looking fields
such as tokens, passwords, cookies, and API keys. A field is masked when its
key contains, in any letter case, one of `auth`, `cookie`, `password`,
`passwd`, `secret`, `token`, `credential`, `api_key`, `apikey`, `api-key`,
`private_key`, `privatekey`, or `private-key`. Matching is on key names only:
a secret inside a string value under an unrelated key is not masked. A string
value that holds a JSON object or array is parsed and masked the same way, so
the text fallback of a tool result (`content[0].text`, which repeats
`structuredContent`) and inline JSON arguments do not carry a masked value in
clear; such a string is recorded as the masked JSON, minified, when something
in it was masked, and unchanged otherwise. Invalid JSON payloads, and payloads
nested deeper than 256 levels, are not recorded raw in redacted mode; they keep
their size and SHA-256.

`--audit-log-mode full` records raw MCP payloads. It requires the explicit flag
and prints a stderr privacy warning during startup. Use it only for intentional
local forensic debugging because MCP payloads can include prompts, file paths,
tool arguments, and tool results.

Audit logs are appended to the configured workspace path. stdout remains
reserved for MCP JSON-RPC in server mode.

## Cancellation

zigars accepts MCP `notifications/cancelled` messages and reuses the request
correlation model for request-id matching. Cancellation is cooperative: active
tool calls expose a request-scoped token to command, workspace-write, ZLS
request, and build server protocol session (`zig build --listen=-`) ports. A
cancelled command or build session has its whole process tree terminated.
Unknown, already-completed, malformed, or non-cancellable targets
are counted in runtime metrics instead of creating a second request identity
system.

Tool calls overlap only in bounded ways (see
[Request Concurrency](architecture.md#request-concurrency)). Over stdio, a
cancellable tool (one that runs a subprocess or backend) runs on a worker
thread. While it runs, up to two calls to read-only tools that run no command
or backend start on side workers when nothing is queued ahead of them; other
`tools/call` requests queue in arrival order and start when the running calls
finish. `ping`, list requests, `resources/read`, `tasks/*`, and
`notifications/cancelled` are answered meanwhile, and a cancel for a call that
is still queued drops it without a response. Over HTTP each request runs on
its connection thread with its own live cancellation token: calls that are not
read-only take turns through a tool gate, read-only calls skip it, and a
cancel flips the running call's token or drops a call that waits at the
gate.

## Startup And Latency Metrics

`zigars_metrics` with `view: "full"` includes startup phase timings, audit status, cancellation
counters, MCP method latency, tool latency, command duration samples, and
bounded percentile summaries. Percentiles are withheld until enough samples are
retained, and all samples are bounded process-local rings.
