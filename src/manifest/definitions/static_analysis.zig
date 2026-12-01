//! Tool definitions for the `static_analysis` group: heuristic and
//! parser-backed workspace source analysis, build graph inspection, test
//! discovery/mapping, risk ranking, refactor planning, and optional
//! compiler-backed layout measurement. All tools are read-only from a
//! workspace perspective unless noted (measure=true writes probe files to
//! .zigars-cache). Confidence limits and tier labels are embedded in results.
const types = @import("../types.zig");
const migration_catalog = @import("../../domain/zig/migration_catalog.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const outputSchema = types.outputSchema;
const tool = types.tool;
const fieldHint = types.fieldHint;
/// Plan for the single-file std.zig.Ast tools (parser/toolchain cross-check included).
const parser_file_plan = "Parser-backed source analysis; parses one Zig file with std.zig.Ast without executing compiler semantic analysis." ++ types.parser_toolchain_plan_note;
/// Mode selector for `zig_imports`. It has no fixed default: an omitted mode
/// follows the arguments (import -> resolve, file -> file, otherwise graph).
const imports_mode_hint = fieldHint("mode", .{ .description = "Import view: \"graph\" scans workspace Zig files for string-literal @import edges (heuristic; output_format=json for the JSON graph); \"file\" lists the @import calls of one file with std.zig.Ast; \"resolve\" classifies one import name (stdlib, builtin, build module, dependency, workspace file, or unresolved). When omitted: resolve if import is set, file if file is set, otherwise graph.", .enum_values = &.{ "graph", "file", "resolve" } });
/// Workspace import graph, one file's parser-backed imports, or one resolved import name.
pub const zig_imports = tool(.{
    .description = "Inspect Zig imports. mode=graph builds a heuristic workspace import graph (text, or JSON with output_format=json); mode=file returns parser-backed @import calls for one file; mode=resolve classifies one import name against stdlib, builtins, build.zig modules, build.zig.zon dependencies, and workspace files. An omitted mode follows the arguments: import selects resolve, file selects file, otherwise graph.",
    .input_schema = schemaWithHints(&.{ .{ "mode", "string", false }, .{ "file", "string", false }, .{ "import", "string", false }, .{ "from", "string", false }, .{ "limit", "integer", false }, .{ "output_format", "string", false } }, &.{
        imports_mode_hint,
        fieldHint("file", .{ .description = "mode=file: workspace-relative Zig file whose @import calls to list.", .path_kind = "input_file" }),
        fieldHint("import", .{ .description = "mode=resolve: the @import string to classify, for example std, a module name, or a relative .zig path." }),
        fieldHint("from", .{ .description = "mode=resolve: workspace file that contains the import, used to resolve relative .zig paths.", .path_kind = "input_file" }),
        fieldHint("output_format", .{ .description = "mode=graph result format: \"text\" summary (default) or structured \"json\" payload.", .default_string = "text", .enum_values = &.{ "text", "json" } }),
    }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Static workspace analysis; mode=graph and mode=resolve read project files without executing backends. mode=file is parser-backed source analysis of one file with std.zig.Ast." ++ types.parser_toolchain_plan_note },
    .static_analysis_tier = .advisory_orientation,
});
/// Detect architecture-neutral import cycles from workspace Zig imports.
pub const zig_import_cycles = tool(.{
    .description = "Detect architecture-neutral import cycles from workspace Zig imports, returning SCCs, cycle paths, topological depths, severity, confidence, and limitations.",
    .input_schema = schema(&.{.{ "limit", "integer", false }}),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Static workspace analysis; post-processes import graph evidence without executing backends or applying project-specific architecture policy." },
    .static_analysis_tier = .advisory_orientation,
});
/// Engine selector for `zig_decl_summary`: parser-backed declarations or a line scan.
const decl_engine_hint = fieldHint("engine", .{ .description = "Declaration engine: \"ast\" (default) parses the file with std.zig.Ast and returns structured declarations with parse status; \"heuristic\" scans declaration-looking lines and returns a text summary, or JSON with output_format=json.", .default_string = "ast", .enum_values = &.{ "ast", "heuristic" } });
/// Summarize declarations in one Zig file (parser-backed by default, or a heuristic line scan).
pub const zig_decl_summary = tool(.{
    .description = "Summarize declarations in a Zig file. engine=ast (default) is parser-backed (std.zig.Ast) with names, kinds, visibility, comptime, depth, and parse status; engine=heuristic is a fast line scan returned as text, or JSON with output_format=json. public_only=true keeps only pub declarations.",
    .input_schema = schemaWithHints(&.{ .{ "file", "string", true }, .{ "engine", "string", false }, .{ "public_only", "boolean", false }, .{ "output_format", "string", false } }, &.{
        decl_engine_hint,
        fieldHint("public_only", .{ .description = "Keep only pub declarations (the public API surface).", .default_bool = false }),
        fieldHint("output_format", .{ .description = "engine=heuristic result format: \"text\" summary (default) or structured \"json\". engine=ast always returns JSON.", .enum_values = &.{ "text", "json" } }),
    }),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = parser_file_plan },
    .static_analysis_tier = .parser_backed,
});
/// Find likely allocation-related call sites in a Zig file.
pub const zig_allocations = tool(.{
    .description = "Find likely allocation-related call sites in a Zig file.",
    .input_schema = schema(&.{.{ "file", "string", true }}),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Static workspace analysis; reads project files and returns deterministic guidance without executing backends." },
    .static_analysis_tier = .advisory_orientation,
});
/// Find likely error-related sites in a Zig file.
pub const zig_error_sets = tool(.{
    .description = "Find likely error-related sites in a Zig file.",
    .input_schema = schema(&.{.{ "file", "string", true }}),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Static workspace analysis; reads project files and returns deterministic guidance without executing backends." },
    .static_analysis_tier = .advisory_orientation,
});
/// List private declaration candidates that need reference checks before deletion.
pub const zig_dead_decl_candidates = tool(.{
    .description = "List private declaration candidates that need reference checks before deletion.",
    .input_schema = schema(&.{.{ "file", "string", true }}),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Static workspace analysis; reads project files and returns deterministic guidance without executing backends." },
    .static_analysis_tier = .advisory_orientation,
});
/// Inputs shared by the build-graph tools: which evidence to allow and the
/// configure-run timeout.
const build_graph_input = schemaWithHints(&.{ .{ "source", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
    fieldHint("source", .{ .description = "Evidence source. \"auto\" (default): on Zig 0.17+ run `zig build --print-configuration`, which executes the project's build.zig, and fall back to the heuristic scan otherwise. \"heuristic\": scan build.zig text only and never run it.", .default_string = "auto", .enum_values = &.{ "auto", "heuristic" } }),
});
/// Plan shared by the build-graph tools (src/app/usecases/static_analysis/compiler_build_graph.zig).
const build_graph_plan = "Runs the configured `zig version` (cached per zig path and PATH); on Zig 0.17+ then runs exactly `zig build --print-configuration` in the workspace root, which executes the project's build.zig, can fetch missing build.zig.zon dependencies, and writes .zig-cache. On older or unknown Zig, when that run fails, or with source=heuristic it scans build.zig/build.zig.zon text without running anything. Results report evidence_source and compiler_probe.";
/// Return the build step graph, artifacts, tests, and options.
pub const zig_build_graph = tool(.{
    .description = "Return the build graph. On Zig 0.17+ it is the compiler-resolved configuration from `zig build --print-configuration` (runs build.zig): steps with dependency edges, top-level step descriptions, artifacts, tests, and -D options. Otherwise, or with source=heuristic, a heuristic build.zig/build.zig.zon scan. evidence_source says which.",
    .input_schema = build_graph_input,
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = build_graph_plan },
    .static_analysis_tier = .compiler_backed,
});
/// Return build steps, artifacts, tests, modules, and zig build commands.
pub const zig_build_targets = tool(.{
    .description = "Return top-level build steps, artifacts, tests, modules, and zig build commands. On Zig 0.17+ steps, artifacts, and tests come from `zig build --print-configuration` (runs build.zig); otherwise, or with source=heuristic, from a heuristic build.zig scan. evidence_source says which.",
    .input_schema = build_graph_input,
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = build_graph_plan },
    .static_analysis_tier = .compiler_backed,
});
/// Discover available `zig build -D...` options.
pub const zig_build_options = tool(.{
    .description = "Discover available `zig build -D...` options. On Zig 0.17+ they are the options the build script registered under `zig build --print-configuration` (runs build.zig), with types and descriptions; otherwise, or with source=heuristic, a heuristic build.zig scan. evidence_source says which.",
    .input_schema = build_graph_input,
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = build_graph_plan },
    .static_analysis_tier = .compiler_backed,
});
/// Map a workspace Zig file to likely build module/artifact/test commands.
pub const zig_file_owner = tool(.{
    .description = "Map a workspace Zig file to likely build module/artifact/test commands.",
    .input_schema = schema(&.{.{ "file", "string", true }}),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Static workspace analysis; reads project files and returns deterministic guidance without executing backends." },
    .static_analysis_tier = .advisory_orientation,
});
/// Engine selector for `zig_test_discover`. It has no fixed default: an
/// omitted engine follows the arguments (file -> ast, otherwise heuristic).
const test_discover_engine_hint = fieldHint("engine", .{ .description = "Test discovery engine: \"heuristic\" scans every workspace Zig file for test declarations and returns a test map (names, likely symbols, test files, and commands); \"ast\" parses one file with std.zig.Ast. When omitted: ast if file is set, otherwise heuristic.", .enum_values = &.{ "heuristic", "ast" } });
/// Discover Zig tests: a workspace test map, or one file's parser-backed test declarations.
pub const zig_test_discover = tool(.{
    .description = "Discover Zig test declarations and runnable test commands. engine=heuristic maps every workspace test declaration to its file, name, likely symbols, and zig test command; engine=ast returns parser-backed test declarations for one file. An omitted engine follows the arguments: file selects ast, otherwise heuristic.",
    .input_schema = schemaWithHints(&.{ .{ "engine", "string", false }, .{ "file", "string", false }, .{ "limit", "integer", false } }, &.{
        test_discover_engine_hint,
        fieldHint("file", .{ .description = "engine=ast: workspace-relative Zig file whose test declarations to parse.", .path_kind = "input_file" }),
        fieldHint("limit", .{ .description = "engine=heuristic: maximum number of test declarations to return.", .default_int = 500, .minimum = 1, .maximum = types.tooling.max_result_limit }),
    }),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Static workspace analysis; engine=heuristic reads project files without executing backends. engine=ast is parser-backed source analysis of one file with std.zig.Ast." ++ types.parser_toolchain_plan_note },
    .static_analysis_tier = .advisory_orientation,
});
/// Resolve requested test filters to actual declared Zig test names.
pub const zig_test_name_resolve = tool(.{
    .description = "Resolve requested test filters to actual declared Zig test names, files, commands, duplicate-name flags, confidence, and limitations.",
    .input_schema = schemaWithHints(&.{ .{ "filters", "string", false }, .{ "limit", "integer", false } }, &.{
        fieldHint("filters", .{ .description = "Comma, whitespace, or newline separated test filters to match against declared test names." }),
    }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Parser-backed test declaration analysis; reads workspace source without executing tests." ++ types.parser_toolchain_plan_note },
    .static_analysis_tier = .parser_backed,
});
/// Inventory likely test helpers, fixtures, fakes, and harness utilities.
pub const zig_test_fixture_inventory = tool(.{
    .description = "Inventory likely test helpers, fixtures, fakes, and harness utilities with bounded usage-site evidence.",
    .input_schema = schema(&.{ .{ "path", "string", false }, .{ "limit", "integer", false } }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Parser-backed and heuristic workspace source analysis; reads project files without executing tests." ++ types.parser_toolchain_plan_note },
    .static_analysis_tier = .parser_backed,
});
/// Catalog safety-relevant Zig source sites for review.
pub const zig_safety_site_catalog = tool(.{
    .description = "Catalog safety-relevant Zig source sites such as @panic, unreachable, catch unreachable, and unchecked casts.",
    .input_schema = schema(&.{ .{ "path", "string", false }, .{ "limit", "integer", false } }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Line-level static source scan; masks obvious comments and strings and returns review prompts without executing code." },
    .static_analysis_tier = .advisory_orientation,
});
/// Aggregate a directory-level Zig module surface.
pub const zig_module_surface = tool(.{
    .description = "Aggregate a directory-level Zig module surface with public exports, re-exports, consumers, unused-export candidates, and role hints.",
    .input_schema = schema(&.{ .{ "path", "string", false }, .{ "limit", "integer", false } }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Parser-backed public declaration aggregation plus source-scan consumers; architecture-neutral and read-only." ++ types.parser_toolchain_plan_note },
    .static_analysis_tier = .parser_backed,
});
/// Build a symbol-scoped static dossier.
pub const zig_symbol_dossier = tool(.{
    .description = "Build a symbol-scoped dossier with declarations, public API membership, callers, tests, module hints, omitted sections, confidence, and limitations.",
    .input_schema = types.schemaWithHints(&.{ .{ "symbol", "string", true }, .{ "limit", "integer", false } }, &.{
        types.fieldHint("symbol", .{ .description = "Declaration name to describe." }),
    }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Architecture-neutral symbol dossier over parser and source-scan evidence; diagnostics/history/lint are explicitly omitted when unavailable." },
    .static_analysis_tier = .advisory_orientation,
});
/// Rank likely insertion sites for a topic.
pub const zig_insertion_sites = tool(.{
    .description = "Rank likely insertion sites for a topic using project-local path, declaration, import-neighborhood, and sibling-pattern evidence.",
    .input_schema = schemaWithHints(&.{ .{ "topic", "string", true }, .{ "path", "string", false }, .{ "limit", "integer", false } }, &.{
        fieldHint("topic", .{ .description = "Feature, symbol, module, or behavior topic to place in the existing codebase." }),
    }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Recommendation-oriented static ranking; reads workspace source and remains architecture-neutral." },
    .static_analysis_tier = .advisory_orientation,
});
/// Scan for Zig release migration sites (0.15 to 0.16 std.io, 0.16 to 0.17 language/std/build) without editing source.
pub const zig_io_migration_scan = tool(.{
    .description = "Scan for Zig release migration sites without editing source: 0.15-0.16 std.io to std.Io, or 0.16-0.17 removed ** repetition, @intFromEnum/@enumFromInt renames, reflection, Allocator, Ast, std.Build, and zig build flag changes. Each finding has a replacement, confidence label, and verification command.",
    .input_schema = schemaWithHints(&.{ .{ "path", "string", false }, .{ "limit", "integer", false }, .{ "migration", "string", false } }, &.{
        fieldHint("migration", .{ .description = "Migration table to apply. Defaults to the migration that ends at the project's Zig release (cached zig version, else build.zig.zon minimum_zig_version): 0.15-0.16 for a 0.16 project, 0.16-0.17 for a 0.17 project or an unknown version.", .enum_values = &migration_catalog.migration_names }),
    }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Line-based, comment/string-masked source scan against a versioned migration table; reads the cached project Zig version without spawning and returns findings and verification commands without editing source." },
    .static_analysis_tier = .advisory_orientation,
});
/// Triage GeneralPurposeAllocator leak stderr into grouped allocation traces.
pub const zig_leak_triage = tool(.{
    .description = "Triage GeneralPurposeAllocator leak stderr into grouped allocation traces, repeated allocation sites, raw frames, and parser limitations.",
    .input_schema = schemaWithHints(&.{ .{ "text", "string", false }, .{ "path", "string", false }, .{ "limit", "integer", false } }, &.{
        fieldHint("text", .{ .description = "Captured GPA leak stderr text. If omitted, path is read from the workspace." }),
        fieldHint("path", .{ .description = "Workspace-relative file containing captured GPA leak stderr." }),
    }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Parser-only stderr analysis; does not execute a symbolizer or inspect host debug information." },
    .static_analysis_tier = .advisory_orientation,
});
/// Diagnose likely comptime failures from source snippets and compiler diagnostics.
pub const zig_comptime_diagnose = tool(.{
    .description = "Diagnose likely comptime failures from source snippets and compiler diagnostic text, labeling parser-only evidence and limitations.",
    .input_schema = schemaWithHints(&.{ .{ "text", "string", false }, .{ "path", "string", false }, .{ "diagnostic", "string", false }, .{ "limit", "integer", false } }, &.{
        fieldHint("diagnostic", .{ .description = "Compiler diagnostic text to mine for comptime-known/runtime-known failure clues." }),
        types.fieldHint("text", .{ .description = "Captured compiler output with comptime errors (for example \"evaluation exceeded\" or \"unable to evaluate\")." }),
    }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Parser-only comptime diagnosis; does not execute compiler probes or claim semantic evaluation." },
    .static_analysis_tier = .advisory_orientation,
});
// Shared catalog hints for the two compiler-backed layout tools (zig_memory_layout
// and zig_abi_layout_diff). Keeping them here avoids duplicating enum text.
const layout_measure_hint = fieldHint("measure", .{ .description = "Run optional standalone compiler-backed layout probes.", .default_bool = false });
const layout_targets_hint = fieldHint("targets", .{ .description = "Space- or comma-separated Zig target triples for compiler-backed measurements." });
const layout_comptime_hint = fieldHint("allow_project_comptime", .{ .description = "Opt in to compiling copied declarations that contain explicit comptime logic; project imports and build.zig remain disallowed.", .default_bool = false });
/// Catalog layout-sensitive Zig declarations for memory and ABI review.
pub const zig_memory_layout = tool(.{
    .description = "Catalog layout-sensitive Zig declarations and, with measure=true, run standalone compiler-backed target measurements without importing project modules or executing build.zig.",
    .input_schema = schemaWithHints(&.{ .{ "path", "string", false }, .{ "limit", "integer", false }, .{ "measure", "boolean", false }, .{ "targets", "string", false }, .{ "allow_project_comptime", "boolean", false }, .{ "timeout_ms", "integer", false } }, &.{ layout_measure_hint, layout_targets_hint, layout_comptime_hint }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .writes_artifacts = true, .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = "Default mode is parser-only; measure=true writes standalone probes under .zigars-cache and runs direct zig build-obj -fno-emit-bin commands with argv evidence." },
    .static_analysis_tier = .compiler_backed,
});
/// Catalog unsafe and boundary-sensitive Zig operations for review.
pub const zig_unsafe_operations_audit = tool(.{
    .description = "Catalog unsafe and boundary-sensitive Zig operations such as casts, unreachable paths, runtime safety toggles, volatile, extern, packed, and anyopaque sites.",
    .input_schema = schema(&.{ .{ "path", "string", false }, .{ "limit", "integer", false } }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Review-oriented source catalog; masks obvious comments and strings and does not claim the operation is incorrect." },
    .static_analysis_tier = .advisory_orientation,
});
/// Plan bounded ABI layout probes for layout-sensitive declarations.
pub const zig_abi_layout_diff = tool(.{
    .description = "Plan ABI layout probes and, with measure=true, compare standalone compiler-backed @sizeOf/@alignOf/@offsetOf/@bitOffsetOf evidence across target triples.",
    .input_schema = schemaWithHints(&.{ .{ "path", "string", false }, .{ "limit", "integer", false }, .{ "measure", "boolean", false }, .{ "targets", "string", false }, .{ "allow_project_comptime", "boolean", false }, .{ "timeout_ms", "integer", false } }, &.{ layout_measure_hint, layout_targets_hint, layout_comptime_hint }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .writes_artifacts = true, .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = "Default mode is parser-only; measure=true writes standalone probes under .zigars-cache and runs direct zig build-obj -fno-emit-bin commands for each declaration/target." },
    .static_analysis_tier = .compiler_backed,
});
/// Inspect git changes and recommend the smallest useful Zig validation commands.
pub const zig_changed_files_plan = tool(.{
    .description = "Inspect git changes and recommend the smallest useful Zig validation commands.",
    .input_schema = schema(&.{.{ "timeout_ms", "integer", false }}),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
    .static_analysis_tier = .advisory_orientation,
});
/// Inspect dependency metadata, local package state, and package hash risks.
pub const zig_dependency_inspect = tool(.{
    .description = "Inspect build.zig.zon dependencies, hashes, local package/cache state, and dependency wiring risks.",
    .input_schema = schema(&.{}),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Static workspace analysis; reads project files and returns deterministic guidance without executing backends." },
    .static_analysis_tier = .advisory_orientation,
});
/// Plan cross-target Zig build/test matrix commands without running them.
pub const zig_target_matrix_plan = tool(.{
    .description = "Plan cross-target Zig build/test matrix commands without running them.",
    .input_schema = types.schemaWithHints(&.{ .{ "targets", "string", false }, .{ "steps", "string", false } }, &.{
        types.fieldHint("targets", .{ .description = "Space- or comma-separated Zig target triples; defaults to native plus common Linux, macOS, Windows, and wasm targets." }),
        types.fieldHint("steps", .{ .description = "Space-separated zig build steps to plan per target.", .default_string = "build test" }),
    }),
    .read_only = true,
    .group = .static_analysis,
    .plan = .{ .pure_analysis = "Command matrix planner; returns candidate build/test commands without running them." },
    .static_analysis_tier = .advisory_orientation,
});
/// Parse Zig test output or run tests and return failing tests, panic clues, and rerun commands.
pub const zig_test_failure_triage = tool(.{
    .description = "Parse Zig test output or run tests and return failing tests, panic clues, and rerun commands.",
    .input_schema = types.schemaWithHints(&.{ .{ "text", "string", false }, .{ "file", "string", false }, .{ "filter", "string", false }, .{ "args", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
        types.fieldHint("text", .{ .description = "Captured test output to triage instead of running the tests." }),
        types.fieldHint("filter", .{ .description = "Test name filter for the test run." }),
    }),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .writes_artifacts = true, .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
    .static_analysis_tier = .compiler_backed,
});
/// Diagnose Zig package/cache directories, git-tracked generated artifacts, and package hash risks.
pub const zig_package_cache_doctor = tool(.{
    .description = "Diagnose Zig package/cache directories, git-tracked generated artifacts, and package hash risks.",
    .input_schema = schema(&.{.{ "timeout_ms", "integer", false }}),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
    .static_analysis_tier = .advisory_orientation,
});
/// Mode selector for `zig_test_select`. It has no fixed default: an omitted
/// mode follows the arguments (symbol -> symbol, otherwise semantic).
const test_select_mode_hint = fieldHint("mode", .{ .description = "Selection basis: \"semantic\" maps files, symbols, or diff text through the parser-backed semantic index; \"heuristic\" matches files and symbols against a line-scanned test map; \"symbol\" ranks likely tests for one symbol by test names, declarations, and source proximity. When omitted: symbol if symbol is set, otherwise semantic.", .enum_values = &.{ "semantic", "heuristic", "symbol" } });
/// Recommend focused Zig test commands from semantic, heuristic, or single-symbol evidence.
pub const zig_test_select = tool(.{
    .description = "Recommend focused Zig test commands for a change, with an explicit zig build test fallback. mode=semantic uses the parser-backed semantic index over files, symbols, or diff text; mode=heuristic matches files and symbols against a line-scanned test map; mode=symbol ranks likely tests for one symbol. An omitted mode follows the arguments: symbol selects symbol, otherwise semantic. Recommendations do not prove that unselected tests can be skipped.",
    .input_schema = schemaWithHints(&.{ .{ "mode", "string", false }, .{ "files", "array", false }, .{ "symbols", "array", false }, .{ "diff", "string", false }, .{ "symbol", "string", false }, .{ "limit", "integer", false } }, &.{
        test_select_mode_hint,
        fieldHint("files", .{ .description = "mode=semantic or heuristic: changed workspace-relative files.", .items = types.tooling.string_items, .list_encoding = .separated_text }),
        fieldHint("symbols", .{ .description = "mode=semantic or heuristic: changed symbol names.", .items = types.tooling.string_items, .list_encoding = .separated_text }),
        fieldHint("diff", .{ .description = "mode=semantic: unified diff text whose touched paths are treated as changed files." }),
        fieldHint("symbol", .{ .description = "mode=symbol: the one symbol whose likely tests to rank." }),
    }),
    .output_schema = outputSchema(.analysis_result),
    .read_only = true,
    .group = .static_analysis,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "mode=semantic reads parser-backed semantic index evidence; mode=heuristic and mode=symbol scan workspace source. All modes recommend commands without running tests." ++ types.parser_toolchain_plan_note },
    .static_analysis_tier = .parser_backed,
});
