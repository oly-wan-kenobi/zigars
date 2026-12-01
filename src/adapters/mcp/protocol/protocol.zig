//! MCP Protocol Layer (Spec 2025-11-25)
//!
//! Protocol version constants and the log level enum zigars negotiates with.
//!
//! Vendored from mcp.zig 0.0.5 `src/protocol/protocol.zig`
//! (https://github.com/muhammad-fiaz/mcp.zig), trimmed to what zigars uses.
//! Copyright (c) 2025 Muhammad Fiaz. MIT License; see `LICENSE` in this
//! directory and `NOTICE.md` at the repository root.

const types = @import("types.zig");

/// Current MCP protocol version supported by this library.
pub const PROTOCOL_VERSION = "2025-11-25";

/// Alias of `PROTOCOL_VERSION`.
pub const VERSION = PROTOCOL_VERSION;

/// List of all MCP protocol versions this library can communicate with.
pub const SUPPORTED_VERSIONS = [_][]const u8{
    "2025-11-25",
    "2025-06-18",
    "2025-03-26",
    "2024-11-05",
};

/// Log severity levels following syslog conventions.
pub const LogLevel = types.LoggingLevel;
