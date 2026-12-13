//! Syntax safety net for source-rewriting tools: a rewrite of a Zig or ZON file
//! is refused when the result has parse errors the input did not have.
//!
//! `std.zig.Ast.parse` is recursive descent, so a pathologically nested input
//! can exhaust the stack. Every parse here is guarded by an iterative token scan
//! (`nestingWithinLimit`) that bounds the recursion the parser can reach; input
//! past the bound is never parsed and the rewrite is refused instead.

const std = @import("std");

const Token = std.zig.Token;

/// Source languages the guard can parse.
pub const Language = enum {
    zig,
    zon,

    /// Parser mode for this language.
    fn mode(self: Language) std.zig.Ast.Mode {
        return switch (self) {
            .zig => .zig,
            .zon => .zon,
        };
    }
};

/// Picks the language from the file extension; null means the guard does not
/// know how to parse the file and leaves it unchecked.
pub fn languageForPath(path: []const u8) ?Language {
    if (std.ascii.endsWithIgnoreCase(path, ".zig")) return .zig;
    if (std.ascii.endsWithIgnoreCase(path, ".zon")) return .zon;
    return null;
}

/// Budget for the parser recursion a source may need before it is parsed. Each
/// open bracket and each token that makes the parser recurse without a bracket
/// is charged a cost roughly proportional to the stack the parser spends on it
/// (measured on a Debug build, about 4 KiB per cost unit at most), so the whole
/// budget keeps the recursive parser within about 2 MiB of stack. Ordinary
/// code uses a small fraction of it.
pub const max_nesting_cost: usize = 512;

/// Cost of one open `{`: a container, block, initializer, or switch body.
const brace_cost: u32 = 8;
/// Cost of one open `(` or `[`.
const group_cost: u32 = 4;
/// Cost of a `fn` prototype whose return type is still being parsed.
const fn_cost: u32 = 4;
/// Cost of any other recursing token (prefix operator, `try`, `if`, ...).
const chain_cost: u32 = 1;

/// Deepest bracket stack the budget can pay for.
const max_depth = max_nesting_cost / group_cost;

/// Bracket kinds tracked by the nesting scan.
const Bracket = enum {
    paren,
    brace,
    bracket,

    /// Cost charged while this bracket is open.
    fn cost(self: Bracket) u32 {
        return if (self == .brace) brace_cost else group_cost;
    }
};

/// Reports whether `source` stays within `max_nesting_cost`, using only the
/// iterative tokenizer. Chains of recursing tokens are tracked per bracket
/// level and released where the parser has unwound them: at `;`, at a list
/// `,`, and after a `}` that is followed by the start of a new statement or
/// declaration. A closer that does not match the innermost open bracket never
/// releases a level, so malformed input is over- rather than under-counted.
pub fn nestingWithinLimit(source: [:0]const u8) bool {
    var kinds: [max_depth + 1]Bracket = undefined;
    var chains: [max_depth + 1]u32 = @splat(0);
    var captures: [max_depth + 1]bool = @splat(false);
    var depth: usize = 0;
    var cost: usize = 0;
    var previous: Token.Tag = .eof;
    var after_brace = false;

    var tokenizer = std.zig.Tokenizer.init(source);
    while (true) {
        const tag = tokenizer.next().tag;
        if (after_brace) {
            after_brace = false;
            if (startsNewStatement(tag)) {
                cost -= chains[depth];
                chains[depth] = 0;
            }
        }
        if (captures[depth] and tag != .identifier and tag != .asterisk and tag != .comma and tag != .pipe) {
            // Not a `|a, *b|` payload after all (a bitwise or): stop holding commas.
            captures[depth] = false;
        }
        switch (tag) {
            .eof => return true,
            .l_paren, .l_brace, .l_bracket => {
                const opened: Bracket = switch (tag) {
                    .l_paren => .paren,
                    .l_brace => .brace,
                    else => .bracket,
                };
                cost += opened.cost();
                if (cost > max_nesting_cost) return false;
                depth += 1;
                kinds[depth] = opened;
                chains[depth] = 0;
                captures[depth] = false;
            },
            .r_paren, .r_brace, .r_bracket => {
                const closed: Bracket = switch (tag) {
                    .r_paren => .paren,
                    .r_brace => .brace,
                    else => .bracket,
                };
                if (depth > 0 and kinds[depth] == closed) {
                    cost -= chains[depth] + closed.cost();
                    depth -= 1;
                    if (closed == .brace) after_brace = true;
                    // `[N]T`, `[]T`, `[*]T`: the element type is parsed by recursion.
                    if (closed == .bracket) {
                        chains[depth] += chain_cost;
                        cost += chain_cost;
                        if (cost > max_nesting_cost) return false;
                    }
                }
            },
            .semicolon => {
                cost -= chains[depth];
                chains[depth] = 0;
                captures[depth] = false;
            },
            .comma => if (!captures[depth]) {
                cost -= chains[depth];
                chains[depth] = 0;
            },
            .pipe => {
                if (captures[depth]) {
                    captures[depth] = false;
                } else if (opensPayload(previous)) {
                    captures[depth] = true;
                }
            },
            else => {
                const charged = recursionCost(tag, previous);
                if (charged != 0) {
                    chains[depth] += charged;
                    cost += charged;
                    if (cost > max_nesting_cost) return false;
                }
            },
        }
        previous = tag;
    }
}

/// Cost of a token after which the parser recurses into an operand, type, or
/// statement without consuming a bracket; zero for every other token. `.?` is
/// a suffix operator, not the optional type prefix, so a `?` right after a `.`
/// is free.
fn recursionCost(tag: Token.Tag, previous: Token.Tag) u32 {
    return switch (tag) {
        .bang,
        .minus,
        .minus_percent,
        .tilde,
        .ampersand,
        .asterisk,
        .arrow,
        .keyword_try,
        .keyword_if,
        .keyword_while,
        .keyword_for,
        .keyword_break,
        .keyword_continue,
        .keyword_comptime,
        .keyword_nosuspend,
        .keyword_resume,
        .keyword_return,
        .keyword_suspend,
        .keyword_defer,
        .keyword_errdefer,
        => chain_cost,
        .keyword_fn => fn_cost,
        .question_mark => if (previous == .period) 0 else chain_cost,
        else => 0,
    };
}

/// Tokens a `|` must follow to open a payload capture (`if (x) |v|`,
/// `else |err|`, `catch |err|`, `=> |v|`, `errdefer |err|`).
fn opensPayload(previous: Token.Tag) bool {
    return switch (previous) {
        .r_paren, .keyword_else, .keyword_catch, .equal_angle_bracket_right, .keyword_errdefer => true,
        else => false,
    };
}

/// Reports whether `tag`, seen right after a closing `}`, can only begin a new
/// statement or declaration. Operators, `else`, and other continuations keep
/// the surrounding expression open, so they do not release its chain.
fn startsNewStatement(tag: Token.Tag) bool {
    return switch (tag) {
        .identifier,
        .builtin,
        .string_literal,
        .multiline_string_literal_line,
        .char_literal,
        .number_literal,
        .doc_comment,
        .container_doc_comment,
        .eof,
        => true,
        .keyword_else, .keyword_catch, .keyword_orelse, .keyword_and, .keyword_or => false,
        else => std.mem.startsWith(u8, @tagName(tag), "keyword_"),
    };
}

/// A parsed tree together with the NUL-terminated copy of the source it indexes.
pub const ParsedSource = struct {
    tree: std.zig.Ast,
    source: [:0]u8,

    /// Releases the tree and its source copy.
    pub fn deinit(self: *ParsedSource, allocator: std.mem.Allocator) void {
        self.tree.deinit(allocator);
        allocator.free(self.source);
        self.* = undefined;
    }
};

/// Parses `source` after the nesting pre-check. Returns null, without parsing,
/// when the source is nested past `max_nesting_cost`. Caller owns the result.
pub fn parseGuarded(allocator: std.mem.Allocator, language: Language, source: []const u8) !?ParsedSource {
    const owned = try allocator.dupeSentinel(u8, source, 0);
    errdefer allocator.free(owned);
    if (!nestingWithinLimit(owned)) {
        allocator.free(owned);
        return null;
    }
    const tree = try std.zig.Ast.parse(allocator, owned, .{ .mode = language.mode() });
    return .{ .tree = tree, .source = owned };
}

/// Counts parse errors in `source`; null when it is nested too deeply to parse.
pub fn parseErrorCount(allocator: std.mem.Allocator, language: Language, source: []const u8) !?usize {
    var parsed = try parseGuarded(allocator, language, source) orelse return null;
    defer parsed.deinit(allocator);
    return parsed.tree.errors.len;
}

/// Outcome of comparing a rewrite against its input.
pub const Status = enum {
    /// The result parses at least as cleanly as the input.
    ok,
    /// The result has parse errors the input did not have.
    new_parse_errors,
    /// The result (or an input needed for comparison) is nested too deeply to verify.
    too_deeply_nested,
    /// The file is neither Zig nor ZON; nothing was verified.
    not_checked,

    /// Stable JSON spelling.
    pub fn text(self: Status) []const u8 {
        return @tagName(self);
    }
};

/// Result of `checkRewrite`. Error counts are null when that side was not parsed.
pub const Check = struct {
    status: Status,
    errors_before: ?usize = null,
    errors_after: ?usize = null,

    /// Whether the rewrite may be written.
    pub fn allowsWrite(self: Check) bool {
        return self.status == .ok or self.status == .not_checked;
    }
};

/// Decides whether rewriting `path` from `before` to `after` keeps it parsing.
/// A result without parse errors is accepted outright; otherwise it must not
/// have more parse errors than the input. A side that cannot be parsed safely
/// fails closed as `too_deeply_nested`.
pub fn checkRewrite(allocator: std.mem.Allocator, path: []const u8, before: []const u8, after: []const u8) !Check {
    const language = languageForPath(path) orelse return .{ .status = .not_checked };
    if (std.mem.eql(u8, before, after)) return .{ .status = .ok };
    const errors_after = try parseErrorCount(allocator, language, after) orelse return .{ .status = .too_deeply_nested };
    if (errors_after == 0) return .{ .status = .ok, .errors_after = 0 };
    const errors_before = try parseErrorCount(allocator, language, before) orelse
        return .{ .status = .too_deeply_nested, .errors_after = errors_after };
    return .{
        .status = if (errors_after > errors_before) .new_parse_errors else .ok,
        .errors_before = errors_before,
        .errors_after = errors_after,
    };
}
