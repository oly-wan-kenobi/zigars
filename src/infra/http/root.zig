//! Public surface of the HTTP transport's file effects: reading and
//! publishing the bearer-token file.
pub const token_file = @import("token_file.zig");

const token_file_tests = @import("token_file_tests.zig");

test {
    _ = token_file;
    _ = token_file_tests;
}
