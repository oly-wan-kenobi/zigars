//! Public surface of the toolchain subsystem: runtime discovery of Zig
//! toolchain settings via `zig env`, and the cached project `zig version`
//! probe used for parser/toolchain mismatch reporting.
pub const env = @import("env.zig");
pub const version_cache = @import("version_cache.zig");

test {
    _ = env;
    _ = version_cache;
    _ = @import("version_cache_tests.zig");
}
