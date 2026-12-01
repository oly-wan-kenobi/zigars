//! Comptime derivations from tool definitions: display titles generated from
//! tool ids, read-only ZLS request detection, side-effect classification, and
//! resolved idempotency. Kept apart from types.zig so the schema vocabulary
//! stays compact; aggregate.zig and annotations.zig consume these.
const std = @import("std");
const types = @import("types.zig");

const ToolDefinition = types.ToolDefinition;
const PlanPolicy = types.PlanPolicy;

/// True for a ZLS request that only reads (hover, definition, references,
/// completion, symbols, diagnostics, rename and code-action previews). Its
/// document sync refreshes zigars' in-memory ZLS session; it changes nothing
/// in the user's environment.
pub fn isZlsReadRequest(plan: PlanPolicy) bool {
    return switch (plan) {
        .zls_request => |zls| !zls.mutates_document_state,
        else => false,
    };
}

/// True when a call can change something a repeated call could compound:
/// source or artifact writes, project or user code, session state, explicit
/// LSP document state, or any tool not declared read-only. Running a
/// configured backend for a read (a version probe, a ZLS query) is not a side
/// effect here.
pub fn hasSideEffects(definition: ToolDefinition) bool {
    const risk = definition.risk;
    return !definition.read_only or
        risk.writes_source or
        risk.writes_artifacts or
        risk.executes_project_code or
        risk.executes_user_command or
        risk.mutates_session_state or
        (risk.mutates_lsp_state and !isZlsReadRequest(definition.plan));
}

/// Id words rendered in a fixed spelling by `generatedTitle`.
const title_words = [_]struct { []const u8, []const u8 }{
    .{ "abi", "ABI" },           .{ "afl", "AFL" },             .{ "api", "API" },
    .{ "ast", "AST" },           .{ "c", "C" },                 .{ "ci", "CI" },
    .{ "deps", "Dependencies" }, .{ "dev", "Dev" },             .{ "env", "Environment" },
    .{ "github", "GitHub" },     .{ "http", "HTTP" },           .{ "io", "I/O" },
    .{ "junit", "JUnit" },       .{ "libfuzzer", "libFuzzer" }, .{ "lldb", "LLDB" },
    .{ "mcp", "MCP" },           .{ "microzig", "MicroZig" },   .{ "osv", "OSV" },
    .{ "qemu", "QEMU" },         .{ "readme", "README" },       .{ "sbom", "SBOM" },
    .{ "scip", "SCIP" },         .{ "semver", "SemVer" },       .{ "std", "Std" },
    .{ "zat", "ZAT" },           .{ "zigars", "Zigars" },       .{ "zlint", "ZLint" },
    .{ "zls", "ZLS" },           .{ "zon", "ZON" },             .{ "zvm", "ZVM" },
};

/// Derives a display title from a tool id: words split on `_`, known
/// acronyms and product names spelled as in `title_words`, every other word
/// capitalized (`zig_build_graph` -> "Zig Build Graph").
pub fn generatedTitle(comptime id: []const u8) []const u8 {
    comptime {
        var title: []const u8 = "";
        var words = std.mem.splitScalar(u8, id, '_');
        while (words.next()) |word| {
            if (word.len == 0) continue;
            const rendered = for (title_words) |pair| {
                if (std.mem.eql(u8, pair[0], word)) break pair[1];
            } else [_]u8{std.ascii.toUpper(word[0])} ++ word[1..];
            title = if (title.len == 0) rendered else title ++ " " ++ rendered;
        }
        return title;
    }
}

/// Resolves a definition's display title (see `ToolDefinition.title`).
pub fn titleOf(comptime id: []const u8, comptime definition: ToolDefinition) []const u8 {
    return definition.title orelse generatedTitle(id);
}

/// Resolves a definition's idempotency (see `ToolDefinition.idempotent`).
pub fn idempotentOf(definition: ToolDefinition) bool {
    return definition.idempotent orelse true;
}
