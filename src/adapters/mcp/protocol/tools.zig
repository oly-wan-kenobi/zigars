//! MCP Tools Module (Spec 2025-11-25)
//!
//! Tool annotation, result, and error types plus the typed argument accessors
//! zigars handlers use. zigars registers and dispatches tools itself in
//! `src/adapters/mcp/server.zig`.
//!
//! Vendored from mcp.zig 0.0.5 `src/server/tools.zig`
//! (https://github.com/muhammad-fiaz/mcp.zig), trimmed to what zigars uses.
//! Copyright (c) 2025 Muhammad Fiaz. MIT License; see `LICENSE` in this
//! directory and `NOTICE.md` at the repository root.

const std = @import("std");

const types = @import("types.zig");

/// Annotations describing tool behavior characteristics for client display and safety.
/// NOTE: all properties are hints, not guarantees.
pub const ToolAnnotations = struct {
    /// A human-readable title for the tool.
    title: ?[]const u8 = null,
    /// If true, the tool does not modify its environment. Default: false.
    readOnlyHint: bool = false,
    /// If true, the tool may perform destructive updates. Default: true.
    destructiveHint: bool = true,
    /// If true, calling repeatedly with same args has no additional effect. Default: false.
    idempotentHint: bool = false,
    /// If true, this tool may interact with an "open world". Default: true.
    openWorldHint: bool = true,
};

/// Result of a tool execution.
pub const ToolResult = struct {
    content: []const types.ContentBlock,
    structuredContent: ?std.json.Value = null,
    is_error: bool = false,
};

/// Errors that can occur during tool execution.
pub const ToolError = error{
    InvalidArguments,
    ExecutionFailed,
    PermissionDenied,
    ResourceNotFound,
    Timeout,
    OutOfMemory,
    Unknown,
};

/// Extracts a string argument from tool arguments by key.
pub fn getString(args: ?std.json.Value, key: []const u8) ?[]const u8 {
    if (args) |a| {
        if (a == .object) {
            if (a.object.get(key)) |val| {
                if (val == .string) {
                    return val.string;
                }
            }
        }
    }
    return null;
}

/// Extracts an integer argument from tool arguments by key.
pub fn getInteger(args: ?std.json.Value, key: []const u8) ?i64 {
    if (args) |a| {
        if (a == .object) {
            if (a.object.get(key)) |val| {
                if (val == .integer) {
                    return val.integer;
                }
            }
        }
    }
    return null;
}

/// Extracts a boolean argument from tool arguments by key.
pub fn getBoolean(args: ?std.json.Value, key: []const u8) ?bool {
    if (args) |a| {
        if (a == .object) {
            if (a.object.get(key)) |val| {
                if (val == .bool) {
                    return val.bool;
                }
            }
        }
    }
    return null;
}

/// Extracts an object argument from tool arguments by key.
pub fn getObject(args: ?std.json.Value, key: []const u8) ?std.json.ObjectMap {
    if (args) |a| {
        if (a == .object) {
            if (a.object.get(key)) |val| {
                if (val == .object) {
                    return val.object;
                }
            }
        }
    }
    return null;
}
