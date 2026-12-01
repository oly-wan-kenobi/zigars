//! MCP Prompts Module (Spec 2025-11-25)
//!
//! Prompt, prompt argument, prompt message, and prompt error types.
//! zigars lists and renders prompts itself in `src/adapters/mcp/server.zig`.
//!
//! Vendored from mcp.zig 0.0.5 `src/server/prompts.zig`
//! (https://github.com/muhammad-fiaz/mcp.zig), trimmed to what zigars uses.
//! Copyright (c) 2025 Muhammad Fiaz. MIT License; see `LICENSE` in this
//! directory and `NOTICE.md` at the repository root.

const std = @import("std");

const types = @import("types.zig");

/// A prompt template exposed by an MCP server.
pub const Prompt = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    arguments: ?[]const PromptArgument = null,
    icons: ?[]const types.Icon = null,
    _meta: ?std.json.Value = null,
    handler: *const fn (user_data: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, args: ?std.json.Value) PromptError![]const PromptMessage,
    user_data: ?*anyopaque = null,
};

/// Argument specification for a prompt.
pub const PromptArgument = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    required: bool = false,
};

/// Message in a prompt result.
pub const PromptMessage = struct {
    role: types.Role,
    content: types.ContentBlock,
};

/// Errors that can occur during prompt operations.
pub const PromptError = error{
    InvalidArguments,
    GenerationFailed,
    OutOfMemory,
    Unknown,
};

/// Creates a user message with the given text content.
pub fn userMessage(text: []const u8) PromptMessage {
    return .{ .role = .user, .content = .{ .text = .{ .text = text } } };
}
