//! Public surface of the toolchain subsystem: Zig toolchain settings from a
//! cached `zig env` snapshot, and the cached project `zig version` probe used
//! for parser/toolchain mismatch reporting.
pub const env = @import("env.zig");
pub const version_cache = @import("version_cache.zig");

test {
    _ = env;
    _ = version_cache;
    _ = @import("env_tests.zig");
    _ = @import("version_cache_tests.zig");
}
