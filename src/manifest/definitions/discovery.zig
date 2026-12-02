//! Tool definitions for the `discovery` group: capability indexes, schema
//! discovery, backend catalog, server health, workspace info, command planning,
//! and toolchain resolution. All pure-analysis tools avoid backend execution
//! and never mutate workspace state; backend-probing tools (zigars_doctor,
//! zig_toolchain_resolve) carry executes_backend risk but remain read-only.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const fieldHint = types.fieldHint;

/// Return the zigars tool catalog: the compact searchable index by default,
/// or the argument, planning, evidence-contract, or full catalog view.
pub const zigars_capabilities = tool(.{
    .title = "Capabilities Catalog",
    .description = "Return the zigars tool catalog. view=index (default) is the compact searchable index: groups with their tools and keywords, common intents with preferred tools and search aliases (fmt, formatter, docs, ZLS, lint, profiling), safety notes, the active profile with its registered_tool_count, and the manifest_tool_count of every zigars tool. view=arguments adds every tool's argument schema and risk metadata, view=planning every tool's planning contract, view=contracts the static-analysis evidence contracts, and view=full returns all of them plus backend setup metadata.",
    .input_schema = schemaWithHints(&.{.{ "view", "string", false }}, &.{
        fieldHint("view", .{ .description = "Catalog view: \"index\" (default) groups, intents, and keywords; \"arguments\" tool argument schemas and risk; \"planning\" tool planning contracts; \"contracts\" static-analysis evidence contracts; \"full\" everything, including backend setup.", .default_string = "index", .enum_values = &.{ "index", "arguments", "planning", "contracts", "full" } }),
    }),
    .read_only = true,
    .group = .discovery,
    .plan = .{ .pure_analysis = "Manifest/catalog lookup; does not execute backends or mutate workspace state." },
});
/// Return packaged setup metadata for Zig, ZLS, zwanzig, zflame, and diff-folded backends.
pub const zigars_backend_catalog = tool(.{
    .title = "Backend Catalog",
    .description = "Return packaged setup metadata for Zig, ZLS, zwanzig, zflame, and diff-folded backends.",
    .input_schema = schema(&.{
        .{ "include_configured_paths", "boolean", false },
    }),
    .read_only = true,
    .group = .discovery,
    .plan = .{ .pure_analysis = "Backend setup catalog lookup; does not execute tools or mutate workspace state." },
});
/// Diagnose common zigars MCP configuration, workspace, backend, and transport problems.
pub const zigars_doctor = tool(.{
    .title = "Zigars Doctor",
    .description = "Diagnose common zigars MCP configuration, workspace, backend, and transport problems.",
    .input_schema = schema(&.{ .{ "probe_backends", "boolean", false }, .{ "timeout_ms", "integer", false } }),
    .read_only = true,
    .group = .discovery,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
});
/// Return workspace and configured backend paths.
pub const zigars_workspace_info = tool(.{
    .title = "Workspace Info",
    .description = "Return workspace and configured backend paths.",
    .input_schema = schema(&.{}),
    .read_only = true,
    .group = .discovery,
    .plan = .{ .pure_analysis = "Manifest/catalog lookup; does not execute backends or mutate workspace state." },
});
/// Return zigars process counters and backend health (view=summary), or the
/// full runtime metrics report with observability rings (view=full).
pub const zigars_metrics = tool(.{
    .title = "Server Metrics",
    .description = "Return in-memory runtime metrics for the current zigars process. view=summary (default): command, ZLS request, and tool error counters, ZLS session status, backend probe cache, and analysis/semantic-index cache state. view=full: the complete report with observed tool and MCP request counts, artifact registry counts, backend health history, ZLS timeline, startup timings, audit and cancellation status, MCP method and tool latency, and command durations.",
    .input_schema = schemaWithHints(&.{.{ "view", "string", false }}, &.{
        fieldHint("view", .{ .description = "Report: \"summary\" (default) counters, ZLS session, and cache state; \"full\" the complete runtime metrics report with bounded observability rings.", .default_string = "summary", .enum_values = &.{ "summary", "full" } }),
    }),
    .read_only = true,
    .group = .discovery,
    .plan = .{ .pure_analysis = "Reads in-memory runtime counters and bounded observability rings; does not execute backends or mutate workspace state." },
});
/// Report HTTP transport support and configured endpoint.
pub const zigars_http_status = tool(.{
    .title = "HTTP Transport Status",
    .description = "Report HTTP transport support and configured endpoint.",
    .input_schema = schema(&.{}),
    .read_only = true,
    .group = .discovery,
    .plan = .{ .pure_analysis = "Manifest/catalog lookup; does not execute backends or mutate workspace state." },
});
/// Return manifest-derived planning support for any registered zigars tool:
/// the exact argv/cwd/timeout for command-backed tools, otherwise the dispatch
/// policy (dynamic backend, ZLS request, apply-gated mutation, artifact, pure
/// analysis, or not plannable).
pub const zig_tool_plan = tool(.{
    .title = "Tool Plan",
    .description = "Return manifest-derived planning support for any registered zigars tool: the exact argv, cwd, timeout, and build-flag verdict for command-backed tools (argv_exact=true), otherwise how the tool is dispatched (dynamic backend command, ZLS request, apply-gated mutation, workspace artifact, pure analysis, or not plannable). Plans only; nothing runs.",
    .input_schema = schemaWithHints(&.{ .{ "tool", "string", true }, .{ "file", "string", false }, .{ "path", "string", false }, .{ "args", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
        fieldHint("file", .{ .description = "Workspace file operand for command-backed tools that take one (resolved inside the workspace)." }),
        fieldHint("path", .{ .description = "Workspace path operand for command-backed tools that take one (resolved inside the workspace)." }),
        fieldHint("args", .{ .description = "Extra arguments the planned command would forward to zig; the plan reports the build-flag policy verdict under args_policy." }),
        types.fieldHint("tool", .{ .description = "Registered tool id to plan, such as zig_build." }),
    }),
    .read_only = true,
    .group = .discovery,
    .plan = .{ .pure_analysis = "Returns manifest-derived planning metadata; does not execute commands or mutate workspace state." },
});
/// Detect active Zig/ZLS versions, project version hints, and installed Zig version managers.
pub const zig_toolchain_resolve = tool(.{
    .title = "Resolve Zig Toolchain",
    .description = "Detect active Zig/ZLS versions, project version hints, and installed Zig version managers.",
    .input_schema = schema(&.{ .{ "probe_managers", "boolean", false }, .{ "timeout_ms", "integer", false } }),
    .read_only = true,
    .group = .discovery,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
});
