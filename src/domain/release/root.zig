//! Release-domain helpers for docs evidence, release notes, and review packs.
pub const builtin_catalog = @import("builtin_catalog.zig");
pub const docs_index = @import("docs_index.zig");
pub const release_model = @import("release_model.zig");

test {
    _ = builtin_catalog;
    _ = docs_index;
    _ = release_model;
    _ = @import("builtin_catalog_tests.zig");
    _ = @import("docs_index_tests.zig");
    _ = @import("release_model_tests.zig");
}
