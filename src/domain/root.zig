//! Domain-level facades and shared value helpers used by higher layers.
//! Import this module to reach all sub-domain roots without knowing internal paths.
pub const profiling = @import("profiling/root.zig");
pub const editing = @import("editing/root.zig");
pub const zig = @import("zig/root.zig");
pub const diagnostics = @import("diagnostics/root.zig");
pub const performance = @import("performance/root.zig");
pub const release = @import("release/root.zig");
pub const trust = @import("trust.zig");
pub const resource_uri = @import("resource_uri.zig");
pub const artifact_paths = @import("artifact_paths.zig");
pub const workspace_paths = @import("workspace_paths.zig");
pub const workspace_scope = @import("workspace_scope.zig");
pub const process_env = @import("process_env.zig");
/// W3C Trace Context and Baggage rules for the reserved request `_meta` keys.
pub const trace_context = @import("trace_context.zig");
pub const backend_paths = @import("backend_paths.zig");
/// Bearer-token rules for the HTTP transport (token syntax, token files).
pub const http_auth = @import("http_auth.zig");
pub const command_timeouts = @import("command_timeouts.zig");
/// Upper bounds for caller-chosen result sizes (limit, max_bytes).
pub const result_limits = @import("result_limits.zig");
pub const shell_words = @import("shell_words.zig");
pub const tool_search = @import("tool_search.zig");
pub const cancellation = @import("cancellation");

test {
    _ = profiling;
    _ = editing;
    _ = zig;
    _ = diagnostics;
    _ = performance;
    _ = release;
    _ = trust;
    _ = resource_uri;
    _ = artifact_paths;
    _ = workspace_paths;
    _ = workspace_scope;
    _ = process_env;
    _ = trace_context;
    _ = backend_paths;
    _ = http_auth;
    _ = command_timeouts;
    _ = shell_words;
    _ = tool_search;
    _ = cancellation;
    _ = @import("evidence_tests.zig");
    _ = @import("trust_tests.zig");
    _ = @import("resource_uri_tests.zig");
    _ = @import("backend_paths_tests.zig");
    _ = @import("http_auth_tests.zig");
    _ = @import("artifact_paths_tests.zig");
    _ = @import("workspace_paths_tests.zig");
    _ = @import("workspace_scope_tests.zig");
    _ = @import("shell_words_tests.zig");
    _ = @import("tool_search_tests.zig");
    _ = @import("trace_context_tests.zig");
}
