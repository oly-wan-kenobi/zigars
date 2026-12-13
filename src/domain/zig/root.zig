//! Zig toolchain-facing domain APIs (analysis, contracts, and output parsing).
pub const analysis = @import("analysis.zig");
pub const backend_catalog = @import("backend_catalog.zig");
pub const backend_contracts = @import("backend_contracts.zig");
pub const build_configuration = @import("build_configuration.zig");
pub const build_protocol = @import("build_protocol.zig");
pub const build_flags = @import("build_flags.zig");
pub const compiler_output = @import("compiler_output.zig");
pub const migration_catalog = @import("migration_catalog.zig");
pub const parser_toolchain = @import("parser_toolchain.zig");
pub const static_analysis_contracts = @import("static_analysis_contracts.zig");
pub const syntax_nesting = @import("syntax_nesting.zig");
pub const test_output = @import("test_output.zig");
pub const zon_dependencies = @import("zon_dependencies.zig");

test {
    _ = analysis;
    _ = backend_catalog;
    _ = backend_contracts;
    _ = build_configuration;
    _ = build_protocol;
    _ = build_flags;
    _ = compiler_output;
    _ = migration_catalog;
    _ = parser_toolchain;
    _ = static_analysis_contracts;
    _ = syntax_nesting;
    _ = test_output;
    _ = zon_dependencies;
    _ = @import("analysis_tests.zig");
    _ = @import("backend_catalog_tests.zig");
    _ = @import("backend_contracts_tests.zig");
    _ = @import("build_configuration_tests.zig");
    _ = @import("build_protocol_tests.zig");
    _ = @import("build_flags_tests.zig");
    _ = @import("compiler_output_tests.zig");
    _ = @import("migration_catalog_tests.zig");
    _ = @import("parser_toolchain_tests.zig");
    _ = @import("static_analysis_contracts_tests.zig");
    _ = @import("syntax_nesting_tests.zig");
    _ = @import("test_output_tests.zig");
    _ = @import("zon_dependencies_tests.zig");
}
