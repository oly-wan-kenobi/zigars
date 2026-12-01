//! Shared input schemas for the performance workflow tool definitions.
//! Splitting these building blocks out of `performance.zig` keeps that file a
//! compact list of public tool declarations; only `pub` declarations in the
//! definition groups contribute manifest entries, so these are imported back.
const types = @import("../types.zig");

const fieldHint = types.fieldHint;
const schema = types.schema;
const schemaWithHints = types.schemaWithHints;

/// Enum hint selecting the pure-analysis coverage operation for `zig_coverage`.
pub const coverage_mode_hint = fieldHint("mode", .{ .description = "Coverage operation: \"map\" normalizes evidence into file/line records, \"diff\" compares current vs baseline rates, \"budget\" checks line-rate and changed-file budgets.", .default_string = "map", .enum_values = &.{ "map", "diff", "budget" } });
/// Union input schema for the merged read-only `zig_coverage` tool; each mode
/// reads only the subset it needs (map: coverage/path/content/format; diff:
/// current/baseline; budget: coverage plus thresholds and changed_files).
pub const coverage_modes_schema = schemaWithHints(&.{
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
pub const coverage_artifact_schema = types.schemaWithHints(&.{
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
pub const coverage_merge_schema = types.schemaWithHints(&.{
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
pub const bench_artifact_schema = types.schemaWithHints(&.{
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
pub const bench_run_schema = types.schemaWithHints(&.{
    .{ "command", "string", true },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    types.fieldHint("command", .{ .description = "Benchmark command line to run with apply=true, split into argv without a shell." }),
});
/// Input schema for benchmark comparison: reads `current`/`baseline` evidence
/// artifacts and optional `threshold_pct` to classify regressions.
pub const bench_compare_schema = types.schemaWithHints(&.{
    .{ "current", "string", false },
    .{ "baseline", "string", false },
    .{ "threshold_pct", "integer", false },
}, &.{
    types.fieldHint("current", .{ .description = "Current benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("baseline", .{ .description = "Baseline benchmark results (zigars benchmark JSON or timing text): inline text or JSON, or a workspace-relative path to a file holding it." }),
    types.fieldHint("threshold_pct", .{ .description = "Regression threshold in percent: a benchmark slower than its baseline by more than this counts as a regression.", .default_int = 5, .minimum = 0, .maximum = 1000 }),
});
/// Input schema for profiler commands, profile content, and backend options.
pub const profiler_schema = schemaWithHints(&.{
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
pub const samply_import_schema = types.tooling.withRequireAny(schemaWithHints(&.{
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
pub const samply_record_schema = schemaWithHints(&.{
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
pub const profile_input_schema = types.schemaWithHints(&.{
    .{ "path", "string", false },
    .{ "content", "string", false },
    .{ "profile", "string", false },
    .{ "limit", "integer", false },
}, &.{
    types.fieldHint("profile", .{ .description = "Samply or Firefox-profile JSON: inline text or JSON, or a workspace-relative path to a file holding it." }),
});
/// Input schema for registering an existing profiler artifact.
pub const profile_artifact_schema = schema(&.{
    .{ "path", "string", true },
    .{ "apply", "boolean", false },
});
/// Input schema for probing tracy-capture availability.
pub const tracy_probe_schema = schemaWithHints(&.{
    .{ "tracy_capture_path", "string", false },
    .{ "probe_backend", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    fieldHint("tracy_capture_path", .{ .description = "Optional; must equal the server-configured tracy-capture (`--backend-path tracy-capture=<path>`, default `tracy-capture` from PATH). Omit to use it." }),
    fieldHint("probe_backend", .{ .description = "Run a backend availability probe for this call.", .default_bool = false }),
});
/// Input schema for generating Tracy instrumentation hints.
pub const tracy_hints_schema = types.schemaWithHints(&.{
    .{ "profile", "string", false },
    .{ "bench", "string", false },
    .{ "limit", "integer", false },
}, &.{
    types.fieldHint("profile", .{ .description = "Profile summary text; mentioning hot functions adds a hotspot zone hint." }),
    types.fieldHint("bench", .{ .description = "Benchmark summary text; mentioning a regression adds benchmark zone hints." }),
});
