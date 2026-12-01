//! Tool definitions for the `performance_workflows` group: coverage (run, map,
//! merge, diff, baseline, budget-check), benchmarking (discover, run, baseline,
//! compare, history, regression gate, perf budget), and profiler integration
//! (Samply record/summary/import/artifact, Tracy plan/probe/capture/artifact/hints,
//! profile-open, profile-regression planner, performance evidence pack).
//! Write-capable tools require apply=true; tools that execute project code or
//! user-supplied commands carry the appropriate executes_* risk flags.
const types = @import("../types.zig");

const fieldHint = types.fieldHint;
const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const group = types.ToolGroup.performance_workflows;

/// Tools that write workspace artifacts only — no command execution.
const artifact_risk = types.ToolRisk{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true };
/// artifact_risk for tools that write to a caller-chosen `output` path, which
/// may replace an existing file.
const artifact_output_risk = types.ToolRisk{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .overwrites_files = true };
/// Tools that execute a user/project command AND write artifacts (e.g. coverage run, bench run).
const command_risk = types.ToolRisk{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_project_code = true, .executes_user_command = true, .overwrites_files = true, .open_world = true };
/// Tools that invoke an optional backend (samply, tracy-capture) AND execute project code AND write artifacts.
const backend_risk = types.ToolRisk{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_backend = true, .executes_project_code = true, .executes_user_command = true, .overwrites_files = true, .open_world = true };

/// Enum hint selecting the pure-analysis coverage operation for `zig_coverage`.
const coverage_mode_hint = fieldHint("mode", .{ .description = "Coverage operation: \"map\" normalizes evidence into file/line records, \"diff\" compares current vs baseline rates, \"budget\" checks line-rate and changed-file budgets.", .default_string = "map", .enum_values = &.{ "map", "diff", "budget" } });
/// Union input schema for the merged read-only `zig_coverage` tool; each mode
/// reads only the subset it needs (map: coverage/path/content/format; diff:
/// current/baseline; budget: coverage plus thresholds and changed_files).
const coverage_modes_schema = schemaWithHints(&.{
    .{ "mode", "string", false },
    .{ "coverage", "string", false },
    .{ "path", "string", false },
    .{ "content", "string", false },
    .{ "format", "string", false },
    .{ "current", "string", false },
    .{ "baseline", "string", false },
    .{ "min_line_rate_bp", "integer", false },
    .{ "min_changed_line_rate_bp", "integer", false },
    .{ "changed_files", "array", false },
    .{ "limit", "integer", false },
}, &.{
    coverage_mode_hint,
    types.fieldHint("coverage", .{ .description = "mode=map or budget: Coverage evidence (LCOV or zigars coverage JSON): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("format", .{ .description = "Coverage evidence format: auto (default) detects LCOV or JSON from the content; lcov forces LCOV; zigars-json forces zigars coverage JSON.", .enum_values = &.{ "auto", "lcov", "zigars-json" }, .default_string = "auto", .accepted_aliases = &.{"json"} }),
    types.fieldHint("current", .{ .description = "mode=diff: current coverage evidence (LCOV or zigars coverage JSON): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("baseline", .{ .description = "mode=diff: baseline coverage evidence (LCOV or zigars coverage JSON): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("min_line_rate_bp", .{ .description = "Minimum overall line coverage in basis points (8000 = 80%).", .default_int = 8000, .minimum = 0, .maximum = 10000 }),
    types.fieldHint("min_changed_line_rate_bp", .{ .description = "Minimum line coverage of changed files in basis points (8000 = 80%).", .minimum = 0, .maximum = 10000 }),
});
/// Input schema reused by coverage artifact tool definitions.
const coverage_artifact_schema = types.schemaWithHints(&.{
    .{ "coverage", "string", false },
    .{ "path", "string", false },
    .{ "content", "string", false },
    .{ "format", "string", false },
    .{ "baseline_id", "string", false },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "limit", "integer", false },
}, &.{
    types.fieldHint("coverage", .{ .description = "Coverage evidence (LCOV or zigars coverage JSON): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("format", .{ .description = "Coverage evidence format: auto (default) detects LCOV or JSON from the content; lcov forces LCOV; zigars-json forces zigars coverage JSON.", .enum_values = &.{ "auto", "lcov", "zigars-json" }, .default_string = "auto", .accepted_aliases = &.{"json"} }),
    types.fieldHint("baseline_id", .{ .description = "Identity label stored with the baseline.", .default_string = "workspace-current" }),
});
/// Input schema reused by coverage merge tool definitions.
const coverage_merge_schema = types.schemaWithHints(&.{
    .{ "current", "string", false },
    .{ "baseline", "string", false },
    .{ "left", "string", false },
    .{ "right", "string", false },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "min_line_rate_bp", "integer", false },
    .{ "min_changed_line_rate_bp", "integer", false },
    .{ "changed_files", "array", false },
}, &.{
    types.fieldHint("current", .{ .description = "First coverage evidence (LCOV or zigars coverage JSON): inline text or JSON, or a workspace-relative path to a file holding it. Alias of left." }),
    types.fieldHint("baseline", .{ .description = "Second coverage evidence (LCOV or zigars coverage JSON): inline text or JSON, or a workspace-relative path to a file holding it. Alias of right." }),
    types.fieldHint("left", .{ .description = "First coverage evidence (LCOV or zigars coverage JSON): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("right", .{ .description = "Second coverage evidence (LCOV or zigars coverage JSON): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("min_line_rate_bp", .{ .description = "Minimum overall line coverage in basis points (8000 = 80%).", .default_int = 8000, .minimum = 0, .maximum = 10000 }),
    types.fieldHint("min_changed_line_rate_bp", .{ .description = "Minimum line coverage of changed files in basis points (8000 = 80%).", .minimum = 0, .maximum = 10000 }),
});
/// Input schema reused by bench artifact tool definitions.
const bench_artifact_schema = types.schemaWithHints(&.{
    .{ "command", "string", false },
    .{ "results", "string", false },
    .{ "current", "string", false },
    .{ "baseline", "string", false },
    .{ "baseline_id", "string", false },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "threshold_pct", "integer", false },
    .{ "limit", "integer", false },
}, &.{
    types.fieldHint("command", .{ .description = "Benchmark command the results came from; recorded with the baseline." }),
    types.fieldHint("results", .{ .description = "Benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("current", .{ .description = "Alternative current benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("baseline", .{ .description = "Earlier benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("baseline_id", .{ .description = "Identity label stored with the baseline.", .default_string = "workspace-current" }),
    types.fieldHint("threshold_pct", .{ .description = "Regression threshold in percent: a benchmark slower than its baseline by more than this counts as a regression.", .default_int = 5, .minimum = 0, .maximum = 1000 }),
});
/// Input schema reused by bench run tool definitions.
const bench_run_schema = types.schemaWithHints(&.{
    .{ "command", "string", true },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    types.fieldHint("command", .{ .description = "Benchmark command line to run with apply=true, split into argv without a shell." }),
});
/// Input schema for benchmark comparison: reads `current`/`baseline` evidence
/// artifacts and optional `threshold_pct` to classify regressions.
const bench_compare_schema = types.schemaWithHints(&.{
    .{ "current", "string", false },
    .{ "baseline", "string", false },
    .{ "threshold_pct", "integer", false },
}, &.{
    types.fieldHint("current", .{ .description = "Current benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("baseline", .{ .description = "Baseline benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("threshold_pct", .{ .description = "Regression threshold in percent: a benchmark slower than its baseline by more than this counts as a regression.", .default_int = 5, .minimum = 0, .maximum = 1000 }),
});
/// Input schema for profiler commands, profile content, and backend options.
const profiler_schema = schemaWithHints(&.{
    .{ "command", "string", false },
    .{ "path", "string", false },
    .{ "content", "string", false },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "samply_path", "string", false },
    .{ "tracy_capture_path", "string", false },
    .{ "probe_backend", "boolean", false },
    .{ "address", "string", false },
    .{ "port", "integer", false },
    .{ "seconds", "integer", false },
    .{ "limit", "integer", false },
}, &.{
    fieldHint("samply_path", .{ .description = "Optional; must equal the server-configured samply (`--backend-path samply=<path>`, default `samply` from PATH). Omit to use it." }),
    fieldHint("tracy_capture_path", .{ .description = "Optional; must equal the server-configured tracy-capture (`--backend-path tracy-capture=<path>`, default `tracy-capture` from PATH). Omit to use it." }),
    fieldHint("probe_backend", .{ .description = "Run a backend availability probe for this call.", .default_bool = false }),
    types.fieldHint("command", .{ .description = "Command to profile; recorded in the capture plan." }),
    types.fieldHint("address", .{ .description = "Address of the Tracy client to capture from.", .default_string = "127.0.0.1" }),
    types.fieldHint("port", .{ .description = "Port of the Tracy client.", .default_int = 8086, .minimum = 1, .maximum = 65535 }),
    types.fieldHint("seconds", .{ .description = "Capture duration in seconds.", .default_int = 5, .minimum = 1, .maximum = 3600 }),
});
/// Input schema for importing profile JSON: exactly the fields the import
/// handler reads (inline `content`, a workspace `path`, or `profile` as either),
/// plus the apply-gated `output` artifact.
const samply_import_schema = types.withRequireAny(schemaWithHints(&.{
    .{ "content", "string", false },
    .{ "path", "string", false },
    .{ "profile", "string", false },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
}, &.{
    fieldHint("content", .{ .description = "Inline Samply or Firefox-profile JSON to import." }),
    fieldHint("path", .{ .description = "Workspace-relative Samply or Firefox-profile JSON file to import.", .path_kind = "input_file" }),
    fieldHint("profile", .{ .description = "Inline profile JSON, or a workspace-relative path to one; used when content and path are absent." }),
    fieldHint("output", .{ .description = "Workspace-relative artifact path for the normalized profile (default .zigars-cache/profile/samply/imported.json).", .path_kind = "output_path" }),
}), &.{&.{ "content", "path", "profile" }});
/// Input schema for recording a Samply capture.
const samply_record_schema = schemaWithHints(&.{
    .{ "command", "string", true },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "samply_path", "string", false },
}, &.{
    fieldHint("samply_path", .{ .description = "Optional; must equal the server-configured samply (`--backend-path samply=<path>`, default `samply` from PATH). Omit to use it." }),
    types.fieldHint("command", .{ .description = "Command to record under samply with apply=true, split into argv without a shell." }),
});
/// Input schema for reading profiler evidence from content or workspace path.
const profile_input_schema = types.schemaWithHints(&.{
    .{ "path", "string", false },
    .{ "content", "string", false },
    .{ "profile", "string", false },
    .{ "limit", "integer", false },
}, &.{
    types.fieldHint("profile", .{ .description = "Samply or Firefox-profile JSON: inline text or JSON, or a workspace-relative path to a file holding it." }),
});
/// Input schema for registering an existing profiler artifact.
const profile_artifact_schema = schema(&.{
    .{ "path", "string", true },
    .{ "apply", "boolean", false },
});
/// Input schema for probing tracy-capture availability.
const tracy_probe_schema = schemaWithHints(&.{
    .{ "tracy_capture_path", "string", false },
    .{ "probe_backend", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    fieldHint("tracy_capture_path", .{ .description = "Optional; must equal the server-configured tracy-capture (`--backend-path tracy-capture=<path>`, default `tracy-capture` from PATH). Omit to use it." }),
    fieldHint("probe_backend", .{ .description = "Run a backend availability probe for this call.", .default_bool = false }),
});
/// Input schema for generating Tracy instrumentation hints.
const tracy_hints_schema = types.schemaWithHints(&.{
    .{ "profile", "string", false },
    .{ "bench", "string", false },
    .{ "limit", "integer", false },
}, &.{
    types.fieldHint("profile", .{ .description = "Profile summary text; mentioning hot functions adds a hotspot zone hint." }),
    types.fieldHint("bench", .{ .description = "Benchmark summary text; mentioning a regression adds benchmark zone hints." }),
});

/// Run a caller-supplied coverage command and optionally write a coverage run artifact.
pub const zig_coverage_run = tool(.{ .description = "Run a caller-supplied coverage command and optionally write a coverage run artifact.", .input_schema = types.schemaWithHints(&.{ .{ "command", "string", true }, .{ "output", "string", false }, .{ "apply", "boolean", false }, .{ "timeout_ms", "integer", false }, .{ "target", "string", false }, .{ "coverage_backend", "string", false }, .{ "coverage_artifacts", "string", false } }, &.{
    types.fieldHint("command", .{ .description = "Coverage command line to run with apply=true, split into argv without a shell." }),
    types.fieldHint("target", .{ .description = "Target label recorded with the run artifact." }),
    types.fieldHint("coverage_backend", .{ .description = "Label of the coverage tool the command uses (for example kcov or llvm-cov), recorded in the artifact.", .default_string = "caller_command" }),
    types.fieldHint("coverage_artifacts", .{ .description = "Where the command writes its coverage output; recorded, not parsed." }),
}), .read_only = false, .group = group, .risk = command_risk, .idempotent = false, .plan = .{ .apply_gated_mutation = "Runs a user command and writes a provenance-tracked coverage run artifact only with apply=true." } });
/// Pure-analysis coverage evidence interpreter; the `mode` argument selects map (normalize), diff (compare to baseline), or budget (threshold check).
pub const zig_coverage = tool(.{ .description = "Interpret supplied coverage evidence without running tests. mode=map normalizes LCOV/zigars coverage into file and line-rate records; mode=diff compares current vs baseline rates; mode=budget evaluates line-rate and changed-file budgets.", .input_schema = coverage_modes_schema, .group = group, .plan = .{ .pure_analysis = "Parses or compares supplied coverage evidence against caller thresholds without running tests." } });
/// Merge two coverage evidence maps into one normalized coverage map.
pub const zig_coverage_merge = tool(.{ .description = "Merge two coverage evidence maps into one normalized coverage map.", .input_schema = coverage_merge_schema, .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes merged coverage artifacts only with apply=true." } });
/// Create or preview a coverage baseline artifact with identity metadata.
pub const zig_coverage_baseline = tool(.{ .description = "Create or preview a coverage baseline artifact with identity metadata.", .input_schema = coverage_artifact_schema, .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes coverage baseline artifacts only with apply=true." } });
/// Discover likely benchmark suites and runnable commands in the workspace.
pub const zig_bench_discover = tool(.{ .description = "Discover likely benchmark suites and runnable commands in the workspace.", .input_schema = schema(&.{.{ "limit", "integer", false }}), .group = group, .plan = .{ .pure_analysis = "Scans workspace files for benchmark conventions." } });
/// Run or preview a benchmark command and normalize timing output.
pub const zig_bench_run = tool(.{ .description = "Run or preview a benchmark command and normalize timing output.", .input_schema = bench_run_schema, .read_only = false, .group = group, .risk = command_risk, .idempotent = false, .plan = .{ .apply_gated_mutation = "Runs a user benchmark command and writes results only with apply=true." } });
/// Create or preview a benchmark baseline artifact.
pub const zig_bench_baseline = tool(.{ .description = "Create or preview a benchmark baseline artifact.", .input_schema = bench_artifact_schema, .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes benchmark baselines only with apply=true." } });
/// Inspect benchmark baseline or history artifacts.
pub const zig_benchmark_history = tool(.{ .description = "Inspect benchmark baseline or history artifacts.", .input_schema = schema(&.{ .{ "path", "string", false }, .{ "limit", "integer", false } }), .group = group, .plan = .{ .pure_analysis = "Reads benchmark history from workspace artifacts." } });
/// Compare current benchmark results to a baseline and classify regressions.
pub const zig_bench_compare = tool(.{ .description = "Compare current benchmark results to a baseline and classify regressions.", .input_schema = bench_compare_schema, .group = group, .plan = .{ .pure_analysis = "Compares supplied benchmark evidence without running commands." } });
/// Gate benchmark comparison evidence and optionally persist a one-shot session result.
pub const zig_bench_regression_gate = tool(.{ .description = "Gate benchmark comparison evidence and optionally persist a one-shot session result.", .input_schema = types.schemaWithHints(&.{ .{ "current", "string", true }, .{ "baseline", "string", true }, .{ "threshold_pct", "integer", false }, .{ "session_id", "string", false }, .{ "apply", "boolean", false } }, &.{
    types.fieldHint("current", .{ .description = "Current benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("baseline", .{ .description = "Baseline benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("threshold_pct", .{ .description = "Regression threshold in percent: a benchmark slower than its baseline by more than this counts as a regression.", .default_int = 5, .minimum = 0, .maximum = 1000 }),
    types.fieldHint("session_id", .{ .description = "Session id to persist the gate result under with apply=true." }),
}), .output_schema = types.outputSchema(.patch_session), .read_only = false, .group = group, .risk = artifact_risk, .idempotent = true, .plan = .{ .workspace_artifact = "Compares supplied benchmark evidence and writes a cache-local session snapshot only with apply=true." } });
/// Evaluate benchmark comparison evidence against a regression budget.
pub const zig_perf_budget_check = tool(.{ .description = "Evaluate benchmark comparison evidence against a regression budget.", .input_schema = types.schemaWithHints(&.{ .{ "comparison", "string", false }, .{ "results", "string", false }, .{ "max_regression_pct", "integer", false } }, &.{
    types.fieldHint("comparison", .{ .description = "Benchmark comparison evidence, such as a zig_bench_compare result: inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("results", .{ .description = "Alternative to comparison: benchmark results evidence." }),
    types.fieldHint("max_regression_pct", .{ .description = "Largest allowed regression in percent before the budget fails.", .default_int = 5, .minimum = 0, .maximum = 1000 }),
}), .group = group, .plan = .{ .pure_analysis = "Checks supplied performance evidence against caller thresholds." } });
/// Plan focused profiling when benchmark comparison evidence indicates regressions.
pub const zig_profile_regression = tool(.{ .description = "Plan focused profiling when benchmark comparison evidence indicates regressions.", .input_schema = types.schemaWithHints(&.{ .{ "comparison", "string", false }, .{ "backend", "string", false }, .{ "command", "string", false }, .{ "threshold_pct", "integer", false } }, &.{
    types.fieldHint("comparison", .{ .description = "Benchmark comparison evidence, such as a zig_bench_compare result: inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("backend", .{ .description = "Profiler to plan for: samply (default) or tracy.", .enum_values = &.{ "samply", "tracy" }, .default_string = "samply" }),
    types.fieldHint("command", .{ .description = "Command to profile; recorded in the plan." }),
    types.fieldHint("threshold_pct", .{ .description = "Regression threshold in percent: a benchmark slower than its baseline by more than this counts as a regression.", .default_int = 5, .minimum = 0, .maximum = 1000 }),
}), .group = group, .plan = .{ .pure_analysis = "Builds a profiling plan from supplied regression evidence." } });
/// Record or preview a Samply profile capture with explicit unavailable-tool behavior.
pub const zig_samply_record = tool(.{ .description = "Record or preview a Samply profile capture with explicit unavailable-tool behavior.", .input_schema = samply_record_schema, .read_only = false, .group = group, .risk = backend_risk, .idempotent = false, .plan = .{ .apply_gated_mutation = "Runs samply and writes profile artifacts only with apply=true." } });
/// Summarize Samply or Firefox-profile JSON evidence.
pub const zig_samply_summary = tool(.{ .description = "Summarize Samply or Firefox-profile JSON evidence.", .input_schema = profile_input_schema, .group = group, .plan = .{ .pure_analysis = "Summarizes supplied profile evidence without invoking a viewer." } });
/// Import profile JSON into a normalized Samply profile artifact.
pub const zig_samply_import = tool(.{ .description = "Import profile JSON into a normalized Samply-compatible artifact.", .input_schema = samply_import_schema, .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes imported profile artifacts only with apply=true." } });
/// Describe and optionally register a Samply profile artifact.
pub const zig_samply_artifact = tool(.{ .description = "Describe and optionally register a Samply profile artifact.", .input_schema = profile_artifact_schema, .read_only = false, .group = group, .risk = artifact_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Registers profile artifacts only with apply=true." } });
/// Return a safe plan for opening a profile artifact in an external viewer.
pub const zig_profile_open = tool(.{ .description = "Return a safe plan for opening a profile artifact in an external viewer.", .input_schema = types.schemaWithHints(&.{ .{ "path", "string", true }, .{ "viewer", "string", false } }, &.{
    types.fieldHint("viewer", .{ .description = "Viewer to name in the plan, such as samply, firefox-profiler, or tracy; zigars never launches it." }),
}), .group = group, .plan = .{ .pure_analysis = "Reports viewer instructions without launching applications." } });
/// Plan Tracy instrumentation and capture prerequisites for the current workspace.
pub const zig_tracy_plan = tool(.{ .description = "Plan Tracy instrumentation and capture prerequisites for the current workspace.", .input_schema = schema(&.{.{ "limit", "integer", false }}), .group = group, .plan = .{ .pure_analysis = "Scans workspace files for Tracy setup signals." } });
/// Probe Tracy capture backend availability with explicit not-probed and unavailable states.
pub const zig_tracy_probe = tool(.{ .description = "Probe Tracy capture backend availability with explicit not-probed and unavailable states.", .input_schema = tracy_probe_schema, .group = group, .risk = .{ .executes_backend = true }, .plan = .{ .dynamic_command = "Optionally runs tracy-capture --help when probe_backend=true." } });
/// Capture or preview a Tracy trace artifact.
pub const zig_tracy_capture = tool(.{ .description = "Capture or preview a Tracy trace artifact.", .input_schema = profiler_schema, .read_only = false, .group = group, .risk = backend_risk, .idempotent = false, .plan = .{ .apply_gated_mutation = "Runs tracy-capture and writes traces only with apply=true." } });
/// Describe and optionally register Tracy trace artifacts.
pub const zig_tracy_artifacts = tool(.{ .description = "Describe and optionally register Tracy trace artifacts.", .input_schema = profile_artifact_schema, .read_only = false, .group = group, .risk = artifact_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Registers Tracy trace artifacts only with apply=true." } });
/// Generate Tracy instrumentation hints from static signals and performance evidence.
pub const zig_tracy_hints = tool(.{ .description = "Generate Tracy instrumentation hints from static signals and performance evidence.", .input_schema = tracy_hints_schema, .group = group, .plan = .{ .pure_analysis = "Produces instrumentation hints without modifying source." } });
/// Build or preview a performance evidence bundle from supplied coverage, benchmark, and profiler evidence.
pub const zig_perf_evidence_pack = tool(.{ .description = "Build or preview a performance evidence bundle from supplied coverage, benchmark, and profiler evidence.", .input_schema = types.schemaWithHints(&.{ .{ "coverage", "string", false }, .{ "benchmarks", "string", false }, .{ "samply", "string", false }, .{ "tracy", "string", false }, .{ "flamegraph", "string", false }, .{ "validation", "string", false }, .{ "output", "string", false }, .{ "apply", "boolean", false } }, &.{
    types.fieldHint("coverage", .{ .description = "Coverage evidence to include." }),
    types.fieldHint("benchmarks", .{ .description = "Benchmark evidence to include." }),
    types.fieldHint("samply", .{ .description = "Samply profile evidence to include." }),
    types.fieldHint("tracy", .{ .description = "Tracy trace evidence to include." }),
    types.fieldHint("flamegraph", .{ .description = "Flamegraph evidence to include." }),
    types.fieldHint("validation", .{ .description = "Validation evidence to include." }),
}), .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes performance evidence bundles only with apply=true." } });
