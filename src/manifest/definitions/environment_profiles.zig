//! Tool definitions for the `environment_profiles` group: toolchain and backend
//! setup guidance, project-profile lifecycle (bootstrap, validate, import, diff;
//! generate and read live in agent.zig as zigars_project_profile), ZVM version
//! management, Zig/ZLS compatibility checking, toolchain
//! pin files, backend verification, and dev-env artifact generation. Write-capable
//! tools carry `writes_require_apply = true`; backend-probing tools carry
//! `executes_backend = true`. Guidance tools are pure-analysis and never issue
//! MCP protocol elicitation — they return advisory questions as data.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const fieldHint = types.fieldHint;

/// Shared field hint for result-shape depth or setup workflow mode.
const mode_hint = fieldHint("mode", .{ .description = "Result shape depth or setup workflow mode.", .default_string = "standard", .enum_values = &.{ "compact", "standard", "deep" } });
/// Shared field hint for selecting a backend; "all" covers all configured backends.
const backend_hint = fieldHint("backend", .{ .description = "Optional backend to plan, verify, or check, or all.", .default_string = "all", .enum_values = &types.tooling.backend_selector_names, .accepted_aliases = &.{"diff_folded"} });
/// Shared field hint for the generated dev-environment artifact format.
const dev_env_kind_hint = fieldHint("kind", .{ .description = "Generated development-environment artifact kind.", .default_string = "mise", .enum_values = &.{ "mise", "asdf", "nix", "devcontainer", "github-actions" } });

/// Return advisory setup questions for unresolved toolchain, profile, and
/// backend ambiguity without mutating the workspace; topic narrows them to
/// project-profile or optional-backend questions.
pub const zigars_setup_guidance = tool(.{
    .description = "Return advisory setup questions, detected facts, and unknowns for unresolved setup ambiguity without mutating the workspace or issuing MCP elicitation. topic=setup (default) covers profile, toolchain-pin, and optional-backend questions; topic=profile covers project-profile and toolchain-pin policy; topic=backend covers optional backend claims, paths, and verification. The profile question appears whenever no project profile exists.",
    .input_schema = schemaWithHints(&.{.{ "topic", "string", false }}, &.{
        fieldHint("topic", .{ .description = "Question set: \"setup\" (default) all setup questions; \"profile\" project-profile and toolchain-pin policy; \"backend\" optional backend claims, paths, and verification.", .default_string = "setup", .enum_values = &.{ "setup", "profile", "backend" } }),
    }),
    .read_only = true,
    .group = .environment_profiles,
    .plan = .{ .pure_analysis = "Workspace/profile inspection only; returns questions, detected facts, unknowns, and next tool suggestions without MCP protocol elicitation." },
});

/// Validate a profile from supplied content or a workspace path.
pub const zigars_profile_validate = tool(.{
    .description = "Validate a project profile v2 from content or .zigars/profile.json and return evidence-labeled findings.",
    .input_schema = schema(&.{ .{ "content", "string", false }, .{ "path", "string", false } }),
    .read_only = true,
    .group = .environment_profiles,
    .plan = .{ .pure_analysis = "Parses profile JSON and reports deterministic schema findings without writing files." },
});

/// Inspect the workspace and propose a profile v2 with detected facts, inferences, unknowns, and confidence.
pub const zigars_profile_bootstrap = tool(.{
    .description = "Inspect the workspace and propose a profile v2 with detected facts, inferences, unknowns, and confidence.",
    .input_schema = schemaWithHints(&.{.{ "mode", "string", false }}, &.{mode_hint}),
    .read_only = true,
    .group = .environment_profiles,
    .plan = .{ .pure_analysis = "Workspace inspection only; generates a proposed profile without writing it." },
});

/// Preview or apply importing a profile into `.zigars/profile.json`.
pub const zigars_profile_import = tool(.{
    .description = "Preview or apply importing a profile v2 into .zigars/profile.json with validation and preimage identity.",
    .input_schema = schema(&.{ .{ "content", "string", true }, .{ "apply", "boolean", false } }),
    .read_only = false,
    .group = .environment_profiles,
    .risk = .{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = "Preview-first workspace artifact mutation; writes .zigars/profile.json only when apply=true." },
});

/// Compare the current profile with supplied content or the generated bootstrap profile.
pub const zigars_profile_diff = tool(.{
    .description = "Compare the current profile with supplied content or the generated bootstrap profile.",
    .input_schema = schema(&.{ .{ "content", "string", false }, .{ "path", "string", false } }),
    .read_only = true,
    .group = .environment_profiles,
    .plan = .{ .pure_analysis = "Reads the current profile and compares stable top-level fields without writing files." },
});

/// Return a reproducible environment pack with toolchain, backend, pin, and checksum state.
pub const zigars_env_pack = tool(.{
    .description = "Return a reproducible environment pack with Zig, ZLS, backend paths, versions, pins, checksums, and compatibility state.",
    .input_schema = schema(&.{ .{ "probe_backends", "boolean", false }, .{ "include_hashes", "boolean", false }, .{ "timeout_ms", "integer", false } }),
    .read_only = true,
    .group = .environment_profiles,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Optionally probes configured backends for versions and hashes; does not mutate tools or workspace files." },
});

/// Preview or apply exporting the reproducible environment pack as a registered workspace artifact.
pub const zigars_env_export = tool(.{
    .description = "Preview or apply exporting the reproducible environment pack as a registered workspace artifact.",
    .input_schema = schema(&.{ .{ "output", "string", false }, .{ "apply", "boolean", false }, .{ "probe_backends", "boolean", false }, .{ "include_hashes", "boolean", false }, .{ "timeout_ms", "integer", false } }),
    .read_only = false,
    .group = .environment_profiles,
    .risk = .{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_backend = true, .overwrites_files = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = "Preview-first artifact write under the configured workspace; also registers provenance when apply=true." },
});

/// Probe ZVM availability, active Zig version, installed versions, and version-manager location without installing or switching.
/// Runs the server-configured ZVM executable four times, so it executes a
/// backend and is not advertised to clients as read-only.
pub const zigars_zvm_probe = tool(.{
    .description = "Run the server-configured ZVM (version, current, ls, where) to report availability, the active Zig version, installed versions, and the ZVM location. Does not install or switch.",
    .input_schema = schemaWithHints(&.{ .{ "zvm_path", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
        fieldHint("zvm_path", .{ .description = "Optional; must equal the server-configured ZVM (`--backend-path zvm=<path>`, default `zvm` from PATH). Omit to use it." }),
    }),
    .read_only = true,
    .group = .environment_profiles,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Runs the server-configured ZVM four times (version, current, ls, where) with a bounded timeout; a zvm_path that differs from the configured executable is refused before anything runs." },
});

/// Return exact ZVM commands to install the requested Zig version without executing them.
pub const zigars_zvm_install_plan = tool(.{
    .description = "Return exact ZVM commands to install the requested Zig version without executing them.",
    .input_schema = schemaWithHints(&.{ .{ "version", "string", true }, .{ "zvm_path", "string", false } }, &.{
        fieldHint("zvm_path", .{ .description = "ZVM path written into the returned plan; nothing runs. Defaults to the server-configured ZVM." }),
        types.fieldHint("version", .{ .description = "Zig version to install with ZVM, such as 0.17.1." }),
    }),
    .read_only = true,
    .group = .environment_profiles,
    .plan = .{ .pure_analysis = "Command plan only; does not install Zig or mutate the developer environment." },
});

/// Return exact ZVM commands to select the requested Zig version without executing them.
pub const zigars_zvm_switch_plan = tool(.{
    .description = "Return exact ZVM commands to select the requested Zig version without executing them.",
    .input_schema = schemaWithHints(&.{ .{ "version", "string", true }, .{ "zvm_path", "string", false } }, &.{
        fieldHint("zvm_path", .{ .description = "ZVM path written into the returned plan; nothing runs. Defaults to the server-configured ZVM." }),
        types.fieldHint("version", .{ .description = "Zig version ZVM should switch to, such as 0.17.1." }),
    }),
    .read_only = true,
    .group = .environment_profiles,
    .plan = .{ .pure_analysis = "Command plan only; does not switch Zig or mutate the developer environment." },
});

/// Check configured Zig and ZLS versions against project hints and each other.
pub const zig_zls_match_check = tool(.{
    .description = "Check configured Zig and ZLS versions against project hints and each other with explicit compatibility evidence.",
    // The check is the version probes, so probe_backends defaults to true here
    // (the generic hint's false would describe a call that compares nothing).
    .input_schema = schemaWithHints(&.{ .{ "probe_backends", "boolean", false }, .{ "timeout_ms", "integer", false } }, &.{
        fieldHint("probe_backends", .{ .description = "Run the bounded `zig version` and `zls --version` probes the comparison is based on; false reports both versions as unknown.", .default_bool = true }),
    }),
    .read_only = true,
    .group = .environment_profiles,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Runs bounded Zig/ZLS version probes and compares the observed release prefixes." },
});

/// Preview or apply a deterministic toolchain pin file.
pub const zig_toolchain_pin = tool(.{
    .description = "Preview or apply a deterministic .zigars/toolchain.json pin file for Zig, ZLS, and optional backend versions.",
    .input_schema = types.schemaWithHints(&.{ .{ "apply", "boolean", false }, .{ "output", "string", false }, .{ "zig_version", "string", false }, .{ "zls_version", "string", false }, .{ "zlint_version", "string", false }, .{ "zwanzig_version", "string", false }, .{ "zflame_version", "string", false }, .{ "diff_folded_version", "string", false } }, &.{
        types.fieldHint("zig_version", .{ .description = "Zig version to record in the pin file; omit to record the probed or catalog version." }),
        types.fieldHint("zls_version", .{ .description = "ZLS version to record in the pin file; omit to record the probed or catalog version." }),
        types.fieldHint("zlint_version", .{ .description = "ZLint version to record in the pin file; omit to record the probed or catalog version." }),
        types.fieldHint("zwanzig_version", .{ .description = "zwanzig version to record in the pin file; omit to record the probed or catalog version." }),
        types.fieldHint("zflame_version", .{ .description = "zflame version to record in the pin file; omit to record the probed or catalog version." }),
        types.fieldHint("diff_folded_version", .{ .description = "diff-folded version to record in the pin file; omit to record the probed or catalog version." }),
    }),
    .read_only = false,
    .group = .environment_profiles,
    .risk = .{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_backend = true, .overwrites_files = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = "Preview-first workspace artifact mutation; writes a pin file only when apply=true." },
});

/// Compare configured toolchain and backend state against a pin file.
pub const zig_toolchain_pin_check = tool(.{
    .description = "Compare configured Zig, ZLS, and backend state against a deterministic .zigars/toolchain.json pin file.",
    .input_schema = schema(&.{ .{ "input", "string", false }, .{ "probe_backends", "boolean", false }, .{ "timeout_ms", "integer", false } }),
    .read_only = true,
    .group = .environment_profiles,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Reads the workspace pin file and optionally probes configured backends; does not mutate tools or files." },
});

/// Return explicit setup commands and verification steps for optional backends without installing anything.
pub const zigars_backend_install_plan = tool(.{
    .description = "Return explicit setup commands and verification steps for optional backends without installing anything.",
    .input_schema = schemaWithHints(&.{ .{ "backend", "string", false }, .{ "manager", "string", false } }, &.{
        backend_hint,
        types.fieldHint("manager", .{ .description = "Version manager the install commands target: manual (default), zvm, mise, or asdf.", .enum_values = &.{ "manual", "zvm", "mise", "asdf" }, .default_string = "manual" }),
    }),
    .read_only = true,
    .group = .environment_profiles,
    .plan = .{ .pure_analysis = "Backend setup plan only; commands are suggestions and are never executed by this tool." },
});

/// Verify configured backend availability with bounded probes and structured unavailable or unsupported states.
pub const zigars_backend_verify = tool(.{
    .description = "Verify configured backend availability with bounded probes and structured unavailable or unsupported states.",
    .input_schema = schemaWithHints(&.{ .{ "backend", "string", false }, .{ "timeout_ms", "integer", false } }, &.{backend_hint}),
    .read_only = true,
    .group = .environment_profiles,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Runs bounded backend probe commands for selected configured executables." },
});

/// Preview or apply pinned mise, asdf, Nix, devcontainer, or GitHub Actions setup artifacts.
pub const zigars_dev_env_generate = tool(.{
    .description = "Preview or apply pinned mise, asdf, Nix, devcontainer, or GitHub Actions setup artifacts.",
    .input_schema = schemaWithHints(&.{ .{ "kind", "string", false }, .{ "output", "string", false }, .{ "apply", "boolean", false } }, &.{dev_env_kind_hint}),
    .read_only = false,
    .group = .environment_profiles,
    .risk = .{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .overwrites_files = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = "Preview-first workspace artifact mutation; writes generated setup files only when apply=true." },
});

/// Return backend conformance plan and optional probe matrix for fake or real backend evidence paths.
pub const zigars_backend_conformance = tool(.{
    .description = "Return backend conformance plan and optional probe matrix for fake or real backend evidence paths.",
    .input_schema = schemaWithHints(&.{ .{ "backend", "string", false }, .{ "probe_backends", "boolean", false }, .{ "timeout_ms", "integer", false } }, &.{backend_hint}),
    .read_only = true,
    .group = .environment_profiles,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Produces conformance scenarios and optionally runs bounded backend probes; full release conformance remains a script-backed verification path." },
});

/// Preview or apply a compact backend evidence pack from the latest conformance report or deterministic unavailable evidence.
pub const zigars_backend_evidence_pack = tool(.{
    .description = "Preview or apply a compact backend evidence pack from the latest conformance report or deterministic unavailable evidence.",
    .input_schema = schema(&.{ .{ "input", "string", false }, .{ "output", "string", false }, .{ "apply", "boolean", false } }),
    .read_only = false,
    .group = .environment_profiles,
    .risk = .{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .overwrites_files = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = "Preview-first workspace artifact write; reads existing conformance evidence and writes a compact pack only when apply=true." },
});
