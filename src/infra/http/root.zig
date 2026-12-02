//! Public surface of the HTTP transport's file effects: reading and
//! publishing the bearer-token file, and removing it on Ctrl-C or SIGTERM.
pub const token_file = @import("token_file.zig");
pub const token_cleanup = @import("token_cleanup.zig");

const token_file_tests = @import("token_file_tests.zig");

test {
    _ = token_file;
    _ = token_cleanup;
    _ = token_file_tests;
}
