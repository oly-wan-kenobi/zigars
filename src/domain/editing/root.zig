//! Editing-domain APIs for patch sessions, workspace path policy decisions,
//! and the syntax-checked source edits behind the refactor tools.
pub const patch_session = @import("patch_session.zig");
pub const path_policy = @import("path_policy.zig");
pub const source_edits = @import("source_edits.zig");
pub const syntax_guard = @import("syntax_guard.zig");

test {
    _ = patch_session;
    _ = path_policy;
    _ = source_edits;
    _ = syntax_guard;
    _ = @import("patch_session_tests.zig");
    _ = @import("path_policy_tests.zig");
    _ = @import("source_edits_tests.zig");
    _ = @import("syntax_guard_tests.zig");
}
