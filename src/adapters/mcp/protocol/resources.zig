//! MCP Resources Module (Spec 2025-11-25)
//!
//! Resource, resource template, resource content, and resource error types.
//! zigars lists and reads resources itself in `src/adapters/mcp/server.zig`.
//!
//! Vendored from mcp.zig 0.0.5 `src/server/resources.zig`
//! (https://github.com/muhammad-fiaz/mcp.zig), trimmed to what zigars uses.
//! Copyright (c) 2025 Muhammad Fiaz. MIT License; see `LICENSE` in this
//! directory and `NOTICE.md` at the repository root.

const std = @import("std");

const types = @import("types.zig");

/// A resource exposed by an MCP server.
pub const Resource = struct {
    uri: []const u8,
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    icons: ?[]const types.Icon = null,
    annotations: ?types.Annotations = null,
    size: ?u64 = null,
    _meta: ?std.json.Value = null,
    handler: *const fn (user_data: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, uri: []const u8) ResourceError!ResourceContent,
    user_data: ?*anyopaque = null,
};

/// Content returned when reading a resource.
pub const ResourceContent = struct {
    uri: []const u8,
    mimeType: ?[]const u8 = null,
    text: ?[]const u8 = null,
    blob: ?[]const u8 = null,
    _meta: ?std.json.Value = null,
};

/// Resource template for dynamic resources with URI parameters.
pub const ResourceTemplate = struct {
    uriTemplate: []const u8,
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    icons: ?[]const types.Icon = null,
    annotations: ?types.Annotations = null,
    _meta: ?std.json.Value = null,
};

/// Errors that can occur during resource operations.
pub const ResourceError = error{
    NotFound,
    AccessDenied,
    ReadFailed,
    InvalidUri,
    OutOfMemory,
    Unknown,
};
