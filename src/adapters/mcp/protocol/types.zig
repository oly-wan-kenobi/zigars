//! MCP Type Definitions (Spec 2025-11-25)
//!
//! The protocol types zigars uses: request ids, roles and log levels,
//! implementation and capability structures, content blocks, resource
//! contents, and tool schema and execution metadata.
//!
//! Vendored from mcp.zig 0.0.5 `src/protocol/types.zig`
//! (https://github.com/muhammad-fiaz/mcp.zig), trimmed to what zigars uses.
//! Copyright (c) 2025 Muhammad Fiaz. MIT License; see `LICENSE` in this
//! directory and `NOTICE.md` at the repository root.

const std = @import("std");

/// Request ID can be a string or integer, used to match responses to requests.
pub const RequestId = union(enum) {
    string: []const u8,
    integer: i64,
};

/// The sender or recipient of messages and data in a conversation.
pub const Role = enum {
    user,
    assistant,

    /// Returns the wire name of the role.
    pub fn toString(self: Role) []const u8 {
        return @tagName(self);
    }
};

/// Log severity levels following syslog conventions (RFC 5424).
pub const LoggingLevel = enum {
    debug,
    info,
    notice,
    warning,
    @"error",
    critical,
    alert,
    emergency,

    /// Returns the wire name of the log level.
    pub fn toString(self: LoggingLevel) []const u8 {
        return @tagName(self);
    }
};

/// Optional annotations for the client. The client can use annotations to
/// inform how objects are used or displayed.
pub const Annotations = struct {
    /// Describes who the intended audience of this object or data is.
    audience: ?[]const Role = null,
    /// Describes how important this data is (1 = most important, 0 = least).
    priority: ?f64 = null,
    /// The moment the resource was last modified (ISO 8601 formatted string).
    lastModified: ?[]const u8 = null,
};

/// An optionally-sized icon that can be displayed in a user interface.
pub const Icon = struct {
    /// A standard URI pointing to an icon resource.
    src: []const u8,
    /// Optional MIME type override (e.g. "image/png", "image/svg+xml").
    mimeType: ?[]const u8 = null,
    /// Optional sizes in WxH format (e.g. "48x48") or "any".
    sizes: ?[]const []const u8 = null,
    /// Optional theme specifier for the icon.
    theme: ?IconTheme = null,

    /// Theme an icon is designed for.
    pub const IconTheme = enum { light, dark };
};

/// Describes the MCP implementation (client or server).
pub const Implementation = struct {
    /// Intended for programmatic or logical use.
    name: []const u8,
    /// Version string.
    version: []const u8,
    /// Intended for UI and end-user contexts.
    title: ?[]const u8 = null,
    /// An optional human-readable description.
    description: ?[]const u8 = null,
    /// Optional set of sized icons.
    icons: ?[]const Icon = null,
    /// An optional URL of the website for this implementation.
    websiteUrl: ?[]const u8 = null,
};

/// Server capabilities advertised during initialization.
pub const ServerCapabilities = struct {
    experimental: ?std.json.Value = null,
    logging: ?LoggingCapability = null,
    completions: ?CompletionsCapability = null,
    prompts: ?PromptsCapability = null,
    resources: ?ResourcesCapability = null,
    tools: ?ToolsCapability = null,
    tasks: ?ServerTasksCapability = null,
};

/// Marker for the server `logging` capability.
pub const LoggingCapability = struct {};
/// Marker for the server `completions` capability.
pub const CompletionsCapability = struct {};

/// Server `prompts` capability flags.
pub const PromptsCapability = struct {
    listChanged: bool = false,
};

/// Server `resources` capability flags.
pub const ResourcesCapability = struct {
    subscribe: bool = false,
    listChanged: bool = false,
};

/// Server `tools` capability flags.
pub const ToolsCapability = struct {
    listChanged: bool = false,
};

/// Server-side task capabilities.
pub const ServerTasksCapability = struct {
    list: ?struct {} = null,
    cancel: ?struct {} = null,
    requests: ?struct {
        tools: ?struct {
            call: ?struct {} = null,
        } = null,
    } = null,
};

/// Client capabilities advertised during initialization.
pub const ClientCapabilities = struct {
    experimental: ?std.json.Value = null,
    roots: ?RootsCapability = null,
    sampling: ?SamplingCapability = null,
    elicitation: ?ElicitationCapability = null,
    tasks: ?ClientTasksCapability = null,
};

/// Client `roots` capability flags.
pub const RootsCapability = struct {
    listChanged: bool = false,
};

/// Client `sampling` capability flags.
pub const SamplingCapability = struct {
    /// Whether the client supports context inclusion.
    context: ?struct {} = null,
    /// Whether the client supports tool use via tools and toolChoice parameters.
    tools: ?struct {} = null,
};

/// Client `elicitation` capability flags.
pub const ElicitationCapability = struct {
    form: ?struct {} = null,
    url: ?struct {} = null,
};

/// Client-side task capabilities.
pub const ClientTasksCapability = struct {
    list: ?struct {} = null,
    cancel: ?struct {} = null,
    requests: ?struct {
        sampling: ?struct {
            createMessage: ?struct {} = null,
        } = null,
        elicitation: ?struct {
            create: ?struct {} = null,
        } = null,
    } = null,
};

/// Text provided to or from an LLM.
pub const TextContent = struct {
    type: []const u8 = "text",
    text: []const u8,
    annotations: ?Annotations = null,
    _meta: ?std.json.Value = null,
};

/// An image provided to or from an LLM.
pub const ImageContent = struct {
    type: []const u8 = "image",
    data: []const u8,
    mimeType: []const u8,
    annotations: ?Annotations = null,
    _meta: ?std.json.Value = null,
};

/// Audio provided to or from an LLM.
pub const AudioContent = struct {
    type: []const u8 = "audio",
    /// The base64-encoded audio data.
    data: []const u8,
    /// The MIME type of the audio.
    mimeType: []const u8,
    annotations: ?Annotations = null,
    _meta: ?std.json.Value = null,
};

/// A resource link that the server is capable of reading.
pub const ResourceLink = struct {
    type: []const u8 = "resource_link",
    icons: ?[]const Icon = null,
    name: []const u8,
    title: ?[]const u8 = null,
    uri: []const u8,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
    annotations: ?Annotations = null,
    size: ?u64 = null,
    _meta: ?std.json.Value = null,
};

/// The contents of a resource, embedded into a prompt or tool call result.
pub const EmbeddedResource = struct {
    type: []const u8 = "resource",
    resource: ResourceContent,
    annotations: ?Annotations = null,
    _meta: ?std.json.Value = null,
};

/// Content block that can be text, image, audio, resource link, or embedded resource.
/// Corresponds to `ContentBlock` in the spec.
pub const ContentBlock = union(enum) {
    text: TextContent,
    image: ImageContent,
    audio: AudioContent,
    resource_link: ResourceLink,
    resource: EmbeddedResource,
};

/// Generic resource content (used in server-side resource handlers).
pub const ResourceContent = struct {
    uri: []const u8,
    mimeType: ?[]const u8 = null,
    text: ?[]const u8 = null,
    blob: ?[]const u8 = null,
    _meta: ?std.json.Value = null,
};

/// JSON Schema for tool input parameters.
pub const InputSchema = struct {
    @"$schema": ?[]const u8 = null,
    type: []const u8 = "object",
    properties: ?std.json.Value = null,
    required: ?[]const []const u8 = null,
    description: ?[]const u8 = null,
};

/// JSON Schema for tool output.
pub const OutputSchema = struct {
    @"$schema": ?[]const u8 = null,
    type: []const u8 = "object",
    properties: ?std.json.Value = null,
    required: ?[]const []const u8 = null,
};

/// Execution-related properties for a tool.
pub const ToolExecution = struct {
    /// "forbidden" | "optional" | "required"
    taskSupport: ?[]const u8 = null,
};
