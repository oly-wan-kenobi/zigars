//! Vendored MCP protocol module, wired by `build.zig` as the named module `mcp`.
//!
//! This is the subset of mcp.zig 0.0.5 that zigars uses: the JSON-RPC 2.0
//! message model and serializer, MCP protocol types and version constants, the
//! tool, resource, and prompt value types, and the transport interface with
//! its stdio implementation. zigars owns request routing and result lifetimes
//! in `src/adapters/mcp/server.zig`; nothing in this module routes requests.
//!
//! Source: https://github.com/muhammad-fiaz/mcp.zig at tag 0.0.5, trimmed to
//! the declarations zigars references. Unused declarations, methods, and
//! constants were removed, two parse/serialize helpers became file-private,
//! and doc comments were added; the kept code is otherwise unchanged, so the
//! bytes zigars puts on the wire are the same as with the upstream package.
//!
//! Copyright (c) 2025 Muhammad Fiaz. Licensed under the MIT License; see
//! `LICENSE` in this directory and `NOTICE.md` at the repository root.

/// JSON-RPC 2.0 messages, parsing, serialization, and error-response factories.
pub const jsonrpc = @import("jsonrpc.zig");
/// MCP protocol version constants and the log level enum.
pub const protocol = @import("protocol.zig");
/// MCP type definitions shared by requests, results, and capabilities.
pub const types = @import("types.zig");
/// Tool result, error, and annotation types plus argument accessors.
pub const tools = @import("tools.zig");
/// Resource, resource template, and resource content types.
pub const resources = @import("resources.zig");
/// Prompt, prompt message, and prompt error types.
pub const prompts = @import("prompts.zig");
/// Transport interface and the newline-delimited stdio transport.
pub const transport = @import("transport.zig");
