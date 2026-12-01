//! Stdio smoke fixtures for environment and profile tool paths.
//! Asserts project-profile lifecycle (generate, read, validate, diff,
//! bootstrap), env-pack, ZVM probe, toolchain pin, dev-env generation,
//! backend install plan, conformance, and evidence-pack tools over the
//! shared `StdioClient` transport.

const std = @import("std");

/// Exercises environment-management and profile tool paths end-to-end.
/// Requires a live server with the fixture workspace already configured;
/// the caller (stdio_fixtures) owns server lifecycle and workspace setup.
pub fn run(client: anytype) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const profile_v2 = try client.callTool("zigars_project_profile", "{\"apply\":false}");
    defer client.allocator.free(profile_v2);
    try client.expectPathJson(profile_v2, "profile.schema_version", .{ .integer = 2 });
    try client.expectPathJson(profile_v2, "applied", .{ .bool = false });
    try client.expectPathString(profile_v2, "mode", "generate");

    const profile_apply = try client.callTool("zigars_project_profile", "{\"apply\":true}");
    defer client.allocator.free(profile_apply);
    try client.expectPathJson(profile_apply, "applied", .{ .bool = true });

    const profile_read = try client.callTool("zigars_project_profile", "{\"mode\":\"read\"}");
    defer client.allocator.free(profile_read);
    try client.expectPathString(profile_read, "mode", "read");
    try client.expectPathJson(profile_read, "exists", .{ .bool = true });
    try client.expectPathJson(profile_read, "validation.valid", .{ .bool = true });

    const profile_validate = try client.callTool("zigars_profile_validate", "{}");
    defer client.allocator.free(profile_validate);
    try client.expectPathJson(profile_validate, "validation.valid", .{ .bool = true });

    const profile_diff = try client.callTool("zigars_profile_diff", "{}");
    defer client.allocator.free(profile_diff);
    try client.expectPathJson(profile_diff, "current_exists", .{ .bool = true });

    const profile_bootstrap = try client.callTool("zigars_profile_bootstrap", "{}");
    defer client.allocator.free(profile_bootstrap);
    try client.expectPathString(profile_bootstrap, "kind", "zigars_profile_bootstrap");
    try client.expectPathString(profile_bootstrap, "path", ".zigars/profile.json");

    const env_pack = try client.callTool("zigars_env_pack", "{\"probe_backends\":false,\"include_hashes\":false}");
    defer client.allocator.free(env_pack);
    try client.expectPathString(env_pack, "kind", "zigars_env_pack");
    try client.expectPathJson(env_pack, "schema_version", .{ .integer = 1 });

    // The server is started with --backend-path zvm=/definitely/missing/zvm, so
    // repeating that path (or omitting it) runs the configured ZVM.
    const zvm_probe = try client.callTool("zigars_zvm_probe", "{\"zvm_path\":\"/definitely/missing/zvm\"}");
    defer client.allocator.free(zvm_probe);
    try client.expectPathJson(zvm_probe, "available", .{ .bool = false });
    try client.expectPathString(zvm_probe, "zvm_path", "/definitely/missing/zvm");

    // Any other zvm_path is refused before anything runs.
    const zvm_refused = try client.callTool("zigars_zvm_probe", "{\"zvm_path\":\"./evil.sh\"}");
    defer client.allocator.free(zvm_refused);
    try client.expectPathString(zvm_refused, "kind", "argument_error");
    try client.expectPathString(zvm_refused, "field", "zvm_path");
    try client.expectPathString(zvm_refused, "configured_path", "/definitely/missing/zvm");
    try client.expectPathString(zvm_refused, "configure_with", "--backend-path zvm=<path>");

    // Forwarded zig args cannot redirect install output outside the workspace.
    const build_prefix = try client.callTool("zig_build", "{\"args\":\"install --prefix /tmp/zigars-prefix-escape\"}");
    defer client.allocator.free(build_prefix);
    try client.expectPathString(build_prefix, "kind", "argument_error");
    try client.expectPathString(build_prefix, "actual", "--prefix");
    try client.expectPathString(build_prefix, "policy_reason", "install_output");

    // Forwarded zig args cannot start the build web interface on any address.
    const build_webui = try client.callTool("zig_build", "{\"args\":\"test --webui=0.0.0.0\"}");
    defer client.allocator.free(build_webui);
    try client.expectPathString(build_webui, "kind", "argument_error");
    try client.expectPathString(build_webui, "actual", "--webui=0.0.0.0");
    try client.expectPathString(build_webui, "policy_reason", "network_listener");

    const zvm_switch = try client.callTool("zigars_zvm_switch_plan", "{\"version\":\"0.16.0\"}");
    defer client.allocator.free(zvm_switch);
    try client.expectPathJson(zvm_switch, "plan_only", .{ .bool = true });
    try client.expectPathJson(zvm_switch, "mutates_environment", .{ .bool = false });

    const toolchain_pin = try client.callTool("zig_toolchain_pin", "{\"apply\":true,\"zig_version\":\"0.16.0\",\"zls_version\":\"0.16.0\"}");
    defer client.allocator.free(toolchain_pin);
    try client.expectPathJson(toolchain_pin, "applied", .{ .bool = true });

    const dev_env = try client.callTool("zigars_dev_env_generate", "{\"kind\":\"mise\",\"apply\":true}");
    defer client.allocator.free(dev_env);
    try client.expectPathJson(dev_env, "applied", .{ .bool = true });

    const backend_plan = try client.callTool("zigars_backend_install_plan", "{\"backend\":\"zflame\",\"manager\":\"manual\"}");
    defer client.allocator.free(backend_plan);
    try client.expectPathJson(backend_plan, "plan_only", .{ .bool = true });
    try client.expectPathString(backend_plan, "plans.0.backend", "zflame");

    const backend_conformance = try client.callTool("zigars_backend_conformance", "{\"backend\":\"zflame\",\"probe_backends\":false}");
    defer client.allocator.free(backend_conformance);
    try client.expectPathString(backend_conformance, "run_state", "plan_only");
    try client.expectPathString(backend_conformance, "scenarios.0.name", "zflame_recursive_folded_svg");

    const backend_evidence = try client.callTool("zigars_backend_evidence_pack", "{\"apply\":false}");
    defer client.allocator.free(backend_evidence);
    try client.expectPathJson(backend_evidence, "evidence.available", .{ .bool = false });
    try client.expectPathJson(backend_evidence, "applied", .{ .bool = false });
}

test "stdio environment fixture exposes run entrypoint" {
    try std.testing.expect(@hasDecl(@This(), "run"));
}
