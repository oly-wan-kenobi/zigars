//! Tool definitions for the `performance_workflows` group: coverage (run, map,
//! merge, diff, baseline, budget-check), benchmarking (discover, run, baseline,
//! compare, history, regression gate, perf budget), and profiler integration
//! (Samply record/summary/import/artifact, Tracy plan/probe/capture/artifact/hints,
//! profile-open, profile-regression planner, performance evidence pack).
//! Write-capable tools require apply=true; tools that execute project code or
//! user-supplied commands carry the appropriate executes_* risk flags.
const types = @import("../types.zig");
const schemas = @import("performance_schemas.zig");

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

/// Run a caller-supplied coverage command and optionally write a coverage run artifact.
pub const zig_coverage_run = tool(.{ .description = "Run a caller-supplied coverage command and optionally write a coverage run artifact.", .input_schema = types.schemaWithHints(&.{ .{ "command", "string", true }, .{ "output", "string", false }, .{ "apply", "boolean", false }, .{ "timeout_ms", "integer", false }, .{ "target", "string", false }, .{ "coverage_backend", "string", false }, .{ "coverage_artifacts", "string", false } }, &.{
    types.fieldHint("command", .{ .description = "Coverage command line to run with apply=true, split into argv without a shell." }),
    types.fieldHint("target", .{ .description = "Target label recorded with the run artifact." }),
    types.fieldHint("coverage_backend", .{ .description = "Label of the coverage tool the command uses (for example kcov or llvm-cov), recorded in the artifact.", .default_string = "caller_command" }),
    types.fieldHint("coverage_artifacts", .{ .description = "Where the command writes its coverage output; recorded, not parsed." }),
}), .read_only = false, .group = group, .risk = command_risk, .idempotent = false, .plan = .{ .apply_gated_mutation = "Runs a user command and writes a provenance-tracked coverage run artifact only with apply=true." } });
/// Pure-analysis coverage evidence interpreter; the `mode` argument selects map (normalize), diff (compare to baseline), or budget (threshold check).
pub const zig_coverage = tool(.{ .description = "Interpret supplied coverage evidence without running tests. mode=map normalizes LCOV/zigars coverage into file and line-rate records; mode=diff compares current vs baseline rates; mode=budget evaluates line-rate and changed-file budgets.", .input_schema = schemas.coverage_modes_schema, .group = group, .plan = .{ .pure_analysis = "Parses or compares supplied coverage evidence against caller thresholds without running tests." } });
/// Merge two coverage evidence maps into one normalized coverage map.
pub const zig_coverage_merge = tool(.{ .description = "Merge two coverage evidence maps into one normalized coverage map.", .input_schema = types.tooling.withRequireAny(schemas.coverage_merge_schema, &.{ &.{ "current", "left" }, &.{ "baseline", "right" } }), .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes merged coverage artifacts only with apply=true." } });
/// Create or preview a coverage baseline artifact with identity metadata.
pub const zig_coverage_baseline = tool(.{ .description = "Create or preview a coverage baseline artifact with identity metadata.", .input_schema = types.tooling.withRequireAny(schemas.coverage_artifact_schema, &.{&.{ "coverage", "path", "content" }}), .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes coverage baseline artifacts only with apply=true." } });
/// Discover likely benchmark suites and runnable commands in the workspace.
pub const zig_bench_discover = tool(.{ .description = "Discover likely benchmark suites and runnable commands in the workspace.", .input_schema = schema(&.{.{ "limit", "integer", false }}), .group = group, .plan = .{ .pure_analysis = "Scans workspace files for benchmark conventions." } });
/// Run or preview a benchmark command and normalize timing output.
pub const zig_bench_run = tool(.{ .description = "Run or preview a benchmark command and normalize timing output.", .input_schema = schemas.bench_run_schema, .read_only = false, .group = group, .risk = command_risk, .idempotent = false, .plan = .{ .apply_gated_mutation = "Runs a user benchmark command and writes results only with apply=true." } });
/// Create or preview a benchmark baseline artifact.
pub const zig_bench_baseline = tool(.{ .description = "Create or preview a benchmark baseline artifact.", .input_schema = schemas.bench_artifact_schema, .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes benchmark baselines only with apply=true." } });
/// Inspect benchmark baseline or history artifacts.
pub const zig_benchmark_history = tool(.{ .description = "Inspect benchmark baseline or history artifacts.", .input_schema = schema(&.{.{ "path", "string", false }}), .group = group, .plan = .{ .pure_analysis = "Reads benchmark history from workspace artifacts." } });
/// Compare current benchmark results to a baseline and classify regressions.
pub const zig_bench_compare = tool(.{ .description = "Compare current benchmark results to a baseline and classify regressions; when no benchmark is comparable the status is no_comparable_benchmarks and passed is false.", .input_schema = schemas.bench_compare_schema, .group = group, .plan = .{ .pure_analysis = "Compares supplied benchmark evidence without running commands." } });
/// Gate benchmark comparison evidence and optionally persist a one-shot session result.
pub const zig_bench_regression_gate = tool(.{ .description = "Gate benchmark comparison evidence and optionally persist a one-shot session result.", .input_schema = types.schemaWithHints(&.{ .{ "current", "string", true }, .{ "baseline", "string", true }, .{ "threshold_pct", "integer", false }, .{ "session_id", "string", false }, .{ "apply", "boolean", false } }, &.{
    types.fieldHint("current", .{ .description = "Current benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("baseline", .{ .description = "Baseline benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("threshold_pct", .{ .description = "Regression threshold in percent: a benchmark slower than its baseline by more than this counts as a regression.", .default_int = 5, .minimum = 0, .maximum = 1000 }),
    types.fieldHint("session_id", .{ .description = "Session id to persist the gate result under with apply=true." }),
}), .output_schema = types.outputSchema(.patch_session), .read_only = false, .group = group, .risk = artifact_risk, .idempotent = true, .plan = .{ .workspace_artifact = "Compares supplied benchmark evidence and writes a cache-local session snapshot only with apply=true." } });
/// Evaluate benchmark comparison evidence against a regression budget.
pub const zig_perf_budget_check = tool(.{ .description = "Evaluate benchmark comparison evidence against a regression budget; missing, truncated, or non-comparison evidence is an error, never a pass.", .input_schema = types.tooling.withRequireAny(types.schemaWithHints(&.{ .{ "comparison", "string", false }, .{ "results", "string", false }, .{ "max_regression_pct", "integer", false } }, &.{
    types.fieldHint("comparison", .{ .description = "Benchmark comparison evidence, such as a zig_bench_compare result: inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("results", .{ .description = "Alias of comparison, used when comparison is absent; it must hold comparison evidence too (raw benchmark results cannot be scored against a budget)." }),
    types.fieldHint("max_regression_pct", .{ .description = "Largest allowed regression in percent before the budget fails; reported regressions without a magnitude always fail.", .default_int = 5, .minimum = 0, .maximum = 1000 }),
}), &.{&.{ "comparison", "results" }}), .group = group, .plan = .{ .pure_analysis = "Checks supplied performance evidence against caller thresholds." } });
/// Plan focused profiling when benchmark comparison evidence indicates regressions.
pub const zig_profile_regression = tool(.{ .description = "Plan focused profiling when benchmark comparison evidence indicates regressions.", .input_schema = types.schemaWithHints(&.{ .{ "comparison", "string", true }, .{ "backend", "string", false }, .{ "command", "string", false }, .{ "threshold_pct", "integer", false } }, &.{
    types.fieldHint("comparison", .{ .description = "Benchmark comparison evidence, such as a zig_bench_compare result: inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("backend", .{ .description = "Profiler to plan for: samply (default) or tracy.", .enum_values = &.{ "samply", "tracy" }, .default_string = "samply" }),
    types.fieldHint("command", .{ .description = "Command to profile; recorded in the plan." }),
    types.fieldHint("threshold_pct", .{ .description = "Regression threshold in percent: only reported regressions slower than their baseline by more than this call for a profile; regressions without a magnitude always count.", .default_int = 5, .minimum = 0, .maximum = 1000 }),
}), .group = group, .plan = .{ .pure_analysis = "Builds a profiling plan from supplied regression evidence." } });
/// Record or preview a Samply profile capture with explicit unavailable-tool behavior.
pub const zig_samply_record = tool(.{ .description = "Record or preview a Samply profile capture with explicit unavailable-tool behavior.", .input_schema = schemas.samply_record_schema, .read_only = false, .group = group, .risk = backend_risk, .idempotent = false, .plan = .{ .apply_gated_mutation = "Runs samply and writes profile artifacts only with apply=true." } });
/// Summarize Samply or Firefox-profile JSON evidence.
pub const zig_samply_summary = tool(.{ .description = "Summarize Samply or Firefox-profile JSON evidence.", .input_schema = schemas.profile_input_schema, .group = group, .plan = .{ .pure_analysis = "Summarizes supplied profile evidence without invoking a viewer." } });
/// Import profile JSON into a normalized Samply profile artifact.
pub const zig_samply_import = tool(.{ .description = "Import profile JSON into a normalized Samply-compatible artifact.", .input_schema = schemas.samply_import_schema, .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes imported profile artifacts only with apply=true." } });
/// Describe and optionally register a Samply profile artifact.
pub const zig_samply_artifact = tool(.{ .description = "Describe and optionally register a Samply profile artifact.", .input_schema = schemas.profile_artifact_schema, .read_only = false, .group = group, .risk = artifact_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Registers profile artifacts only with apply=true." } });
/// Return a safe plan for opening a profile artifact in an external viewer.
pub const zig_profile_open = tool(.{ .description = "Return a safe plan for opening a profile artifact in an external viewer.", .input_schema = types.schemaWithHints(&.{ .{ "path", "string", true }, .{ "viewer", "string", false } }, &.{
    types.fieldHint("viewer", .{ .description = "Viewer to name in the plan, such as samply, firefox-profiler, or tracy; zigars never launches it." }),
}), .group = group, .plan = .{ .pure_analysis = "Reports viewer instructions without launching applications." } });
/// Plan Tracy instrumentation and capture prerequisites for the current workspace.
pub const zig_tracy_plan = tool(.{ .description = "Plan Tracy instrumentation and capture prerequisites for the current workspace.", .input_schema = schema(&.{.{ "limit", "integer", false }}), .group = group, .plan = .{ .pure_analysis = "Scans workspace files for Tracy setup signals." } });
/// Probe Tracy capture backend availability with explicit not-probed and unavailable states.
pub const zig_tracy_probe = tool(.{ .description = "Probe Tracy capture backend availability with explicit not-probed and unavailable states.", .input_schema = schemas.tracy_probe_schema, .group = group, .risk = .{ .executes_backend = true }, .plan = .{ .dynamic_command = "Optionally runs tracy-capture --help when probe_backend=true." } });
/// Capture or preview a Tracy trace artifact.
pub const zig_tracy_capture = tool(.{ .description = "Capture or preview a Tracy trace artifact.", .input_schema = schemas.profiler_schema, .read_only = false, .group = group, .risk = backend_risk, .idempotent = false, .plan = .{ .apply_gated_mutation = "Runs tracy-capture and writes traces only with apply=true." } });
/// Describe and optionally register Tracy trace artifacts.
pub const zig_tracy_artifacts = tool(.{ .description = "Describe and optionally register Tracy trace artifacts.", .input_schema = schemas.profile_artifact_schema, .read_only = false, .group = group, .risk = artifact_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Registers Tracy trace artifacts only with apply=true." } });
/// Generate Tracy instrumentation hints from static signals and performance evidence.
pub const zig_tracy_hints = tool(.{ .description = "Generate Tracy instrumentation hints from static signals and performance evidence.", .input_schema = schemas.tracy_hints_schema, .group = group, .plan = .{ .pure_analysis = "Produces instrumentation hints without modifying source." } });
/// Build or preview a performance evidence bundle from supplied coverage, benchmark, and profiler evidence.
pub const zig_perf_evidence_pack = tool(.{ .description = "Build or preview a performance evidence bundle from supplied coverage, benchmark, and profiler evidence; a bundle with no evidence reports status no_evidence and is not ready for review.", .input_schema = types.schemaWithHints(&.{ .{ "coverage", "string", false }, .{ "benchmarks", "string", false }, .{ "samply", "string", false }, .{ "tracy", "string", false }, .{ "flamegraph", "string", false }, .{ "validation", "string", false }, .{ "output", "string", false }, .{ "apply", "boolean", false } }, &.{
    types.fieldHint("coverage", .{ .description = "Coverage evidence to include." }),
    types.fieldHint("benchmarks", .{ .description = "Benchmark evidence to include." }),
    types.fieldHint("samply", .{ .description = "Samply profile evidence to include." }),
    types.fieldHint("tracy", .{ .description = "Tracy trace evidence to include." }),
    types.fieldHint("flamegraph", .{ .description = "Flamegraph evidence to include." }),
    types.fieldHint("validation", .{ .description = "Validation evidence to include." }),
}), .read_only = false, .group = group, .risk = artifact_output_risk, .idempotent = true, .plan = .{ .apply_gated_mutation = "Writes performance evidence bundles only with apply=true." } });
