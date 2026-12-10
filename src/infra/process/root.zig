//! Re-exports the process subsystem: subprocess execution (command),
//! process-tree spawning and termination (process_tree), child-environment
//! allowlisting (child_env), CommandRunner port adapter (command_runner), the
//! InteractiveProcess port adapter (interactive), the stop-on-signal registry
//! of live process groups (shutdown), and synchronization helpers (sync). Import this module to access all process primitives at once.
pub const child_env = @import("child_env.zig");
pub const command_runner = @import("command_runner.zig");
pub const command = @import("command.zig");
pub const interactive = @import("interactive.zig");
pub const process_tree = @import("process_tree.zig");
pub const shutdown = @import("shutdown.zig");
pub const sync = @import("sync.zig");

const command_runner_tests = @import("command_runner_tests.zig");
const command_tests = @import("command_tests.zig");
const interactive_tests = @import("interactive_tests.zig");
const sync_tests = @import("sync_tests.zig");

test {
    _ = child_env;
    _ = command_runner;
    _ = command;
    _ = interactive;
    _ = process_tree;
    _ = shutdown;
    _ = sync;
    _ = command_runner_tests;
    _ = command_tests;
    _ = interactive_tests;
    _ = sync_tests;
}
