//! Thin re-export shim that exposes domain-layer backend catalog types at the
//! infra/backends boundary.  All types and values originate in
//! src/domain/zig/backend_catalog.zig; nothing is defined here.
const catalog = @import("../../domain/zig/backend_catalog.zig");

/// Default Zig version advertised by the backend catalog.
pub const supported_zig_version = catalog.supported_zig_version;
/// Project Zig releases zigars supports, oldest first.
pub const supported_zig_window = catalog.supported_zig_window;
/// Backend metadata contract used by environment and catalog renderers.
pub const Backend = catalog.Backend;
/// Configured executable paths for optional backend integrations.
pub const Paths = catalog.Paths;
/// Static backend definitions exposed by the catalog.
pub const backends = catalog.backends;
