//! Conservative pre-scan that bounds how deeply `std.zig.Ast.parse` recurses.
//!
//! The standard library parser is recursive descent, so its native stack use
//! grows with source nesting and a hostile (or merely generated) file can
//! overflow the stack of the process that parses it in-process. `scan` walks
//! the token stream once, without allocating, and estimates the deepest
//! parser recursion in weighted units. Callers must run it before every
//! in-process `std.zig.Ast.parse` (Zig and ZON mode alike) and refuse to parse
//! when the estimate is above `max_units`.
//!
//! The estimate is an upper bound, not an exact depth: anything the scanner
//! cannot prove to be flat is counted as nested.
const std = @import("std");

const Tag = std.zig.Token.Tag;

/// Largest estimate that is still handed to the in-process parser. One unit
/// is about 1.75 KiB of parser stack in a Debug build, so the cap keeps a
/// parse below roughly 2 MiB there and far lower in release builds.
pub const max_units: u32 = 1024;

/// Open `(`, `[` or `{`: a nested expression, block or container.
const bracket_units: u32 = 16;
/// Keyword that restarts a full expression or statement below itself.
const heavy_units: u32 = 8;
/// Prefix operator or type prefix.
const light_units: u32 = 2;
/// One `else if` link of a statement-level chain with block bodies.
const else_if_units: u32 = 1;

const max_levels: usize = max_units / bracket_units + 2;

pub const Error = error{NestingTooDeep};

/// Short reason shared by callers that surface the rejection.
pub const too_deep_message = "source nesting is too deep to parse in-process";

pub const Report = struct {
    /// Highest estimate reached; stops growing once the limit is crossed.
    peak_units: u32 = 0,
    too_deep: bool = false,
    /// Byte offset of the token that crossed the limit, when `too_deep`.
    offset: usize = 0,
};

/// Returns `error.NestingTooDeep` when `source` must not be parsed in-process.
pub fn check(source: [:0]const u8) Error!void {
    if (scan(source).too_deep) return error.NestingTooDeep;
}

const Kind = enum { root, paren, bracket, brace };
const ParenHead = enum {
    other,
    cond_if,
    cond_while,
    cond_for,
    while_continue,
    /// Argument of `struct(`, `union(` or `enum(`: a container brace follows.
    container_arg,
    /// Operand of `switch (`: the prong list brace follows.
    switch_arg,
};
const IfState = enum { none, cond, after_cond, after_body, after_else };
/// Progress through a named function declaration, `fn name(...) Ret {`.
const FnDecl = enum { none, named, params_open, after_params };

const Level = struct {
    kind: Kind,
    /// Brace that is certainly a statement block (never an initializer).
    block: bool = false,
    /// `[` opened where an array or pointer type prefix may start.
    prefix_bracket: bool = false,
    /// Paren that is the condition of a statement-level `if`.
    stmt_if_cond: bool = false,
    /// Brace that is the body of a statement-level `if`.
    stmt_if_body: bool = false,
    head: ParenHead = .other,
    /// Weighted count of pending recursion at this level.
    chain: u32 = 0,
    /// Part of `chain` that survives a comma: statement keywords seen before
    /// the first comma since the last statement boundary.
    floor: u32 = 0,
    comma_seen: bool = false,
    at_stmt_start: bool = false,
    after_rbrace: bool = false,
    if_state: IfState = .none,
    last_paren_head: ParenHead = .other,
    /// Paren that holds the parameter list of a named function declaration.
    fn_params: bool = false,
    fn_decl: FnDecl = .none,
};

/// Estimates parser recursion for `source` in either Zig or ZON syntax.
pub fn scan(source: [:0]const u8) Report {
    var tokenizer = std.zig.Tokenizer.init(source);
    var levels: [max_levels]Level = undefined;
    levels[0] = .{ .kind = .root };
    var depth: usize = 0;
    var total: u32 = 0;
    var report: Report = .{};
    var prev: Tag = .eof;
    var prev2: Tag = .eof;
    var in_payload = false;

    while (true) {
        const token = tokenizer.next();
        const tag = token.tag;
        switch (tag) {
            .eof => break,
            // Doc comments never open or close a construct.
            .doc_comment, .container_doc_comment => continue,
            else => {},
        }
        defer {
            prev2 = prev;
            prev = tag;
        }

        // Capture lists (`|a, *b|`) are consumed while the construct that owns
        // them is still on the parser stack, so their commas reset nothing.
        if (in_payload) {
            switch (tag) {
                .identifier, .comma => continue,
                // A `|` after `)` may be a bitwise or rather than a capture
                // (`(a) | * * u8`), and then each `*` is a pointer type prefix
                // the parser recurses into, so it is charged either way.
                .asterisk => {
                    add(&levels[depth], &total, light_units, false);
                    if (total > report.peak_units) report.peak_units = total;
                    if (total > max_units) return tooDeep(report, token.loc.start);
                    continue;
                },
                .pipe => {
                    in_payload = false;
                    continue;
                },
                else => in_payload = false,
            }
        } else if (tag == .pipe and opensPayload(prev)) {
            in_payload = true;
            continue;
        }

        var top = &levels[depth];
        if (top.after_rbrace) {
            top.after_rbrace = false;
            // A closing brace followed by a token that can only begin a new
            // statement, declaration or operand ends everything pending here.
            if (startsStatement(tag)) hardReset(top, &total);
        }

        switch (tag) {
            .l_paren, .l_bracket, .l_brace => {
                var level: Level = .{ .kind = .paren };
                switch (tag) {
                    .l_paren => {
                        level.head = parenHead(prev, prev2, top.last_paren_head);
                        level.stmt_if_cond = top.if_state == .cond;
                        if (!level.stmt_if_cond) top.if_state = .none;
                        if (top.fn_decl == .named) {
                            level.fn_params = true;
                            top.fn_decl = .params_open;
                        }
                    },
                    .l_bracket => {
                        level.kind = .bracket;
                        level.prefix_bracket = !endsOperand(prev, prev2);
                        top.if_state = .none;
                        if (top.fn_decl == .named) top.fn_decl = .none;
                    },
                    else => {
                        level.kind = .brace;
                        if (top.fn_decl == .named) top.fn_decl = .none;
                        // A return type expression never takes an init list,
                        // so after the parameters of a named function the
                        // first brace that does not open a container, error
                        // set or switch is the body block.
                        const fn_body = top.fn_decl == .after_params and opensFnBody(prev, top.last_paren_head);
                        if (fn_body) top.fn_decl = .none;
                        level.block = fn_body or provesBlock(prev, prev2, top.last_paren_head);
                        level.at_stmt_start = level.block;
                        level.stmt_if_body = level.block and top.if_state == .after_cond;
                        if (!level.stmt_if_body) top.if_state = .none;
                    },
                }
                top.at_stmt_start = false;
                if (depth + 1 >= max_levels) return tooDeep(report, token.loc.start);
                depth += 1;
                levels[depth] = level;
                total += bracket_units;
            },
            .r_paren, .r_bracket, .r_brace => {
                // A closer only ends the level it matches; a stray one never
                // makes the parser return from a level it has entered.
                const matches = switch (tag) {
                    .r_paren => top.kind == .paren,
                    .r_bracket => top.kind == .bracket,
                    else => top.kind == .brace,
                };
                if (matches) {
                    const closed = top.*;
                    total -= bracket_units + closed.chain;
                    depth -= 1;
                    top = &levels[depth];
                    switch (closed.kind) {
                        .paren => {
                            top.last_paren_head = closed.head;
                            if (closed.fn_params) top.fn_decl = .after_params;
                            top.if_state = if (closed.stmt_if_cond) .after_cond else .none;
                        },
                        .bracket => {
                            top.if_state = .none;
                            if (closed.prefix_bracket) add(top, &total, light_units, false);
                        },
                        else => {
                            top.if_state = if (closed.stmt_if_body) .after_body else .none;
                            top.after_rbrace = true;
                        },
                    }
                }
            },
            .semicolon => hardReset(top, &total),
            .comma => {
                top.comma_seen = true;
                top.fn_decl = .none;
                total -= top.chain - top.floor;
                top.chain = top.floor;
                top.if_state = .none;
                top.at_stmt_start = false;
            },
            .keyword_if => {
                if (top.block and top.at_stmt_start) {
                    add(top, &total, heavy_units, true);
                    top.if_state = .cond;
                } else if (top.if_state == .after_else) {
                    add(top, &total, else_if_units, true);
                    top.if_state = .cond;
                } else {
                    add(top, &total, heavy_units, true);
                    top.if_state = .none;
                }
                top.at_stmt_start = false;
            },
            .keyword_else => {
                if (top.if_state == .after_body) {
                    top.if_state = .after_else;
                } else {
                    add(top, &total, light_units, true);
                    top.if_state = .none;
                }
                top.at_stmt_start = false;
            },
            else => {
                // Only a declaration names its function; a function type
                // (`fn (u8) void`) has no body to recognize.
                if (tag == .identifier and prev == .keyword_fn) {
                    top.fn_decl = .named;
                } else if (top.fn_decl == .named or tag == .equal) {
                    top.fn_decl = .none;
                }
                const weight = tokenWeight(tag, prev, prev2);
                if (weight != 0) add(top, &total, weight, keepsStatementOpen(tag));
                top.if_state = .none;
                top.at_stmt_start = false;
            },
        }

        if (total > report.peak_units) report.peak_units = total;
        if (total > max_units) return tooDeep(report, token.loc.start);
    }
    return report;
}

fn tooDeep(report: Report, offset: usize) Report {
    var out = report;
    out.too_deep = true;
    out.offset = offset;
    if (out.peak_units <= max_units) out.peak_units = max_units + 1;
    return out;
}

fn add(level: *Level, total: *u32, weight: u32, statement_keyword: bool) void {
    level.chain += weight;
    total.* += weight;
    if (statement_keyword and !level.comma_seen) level.floor += weight;
}

fn hardReset(level: *Level, total: *u32) void {
    total.* -= level.chain;
    level.chain = 0;
    level.floor = 0;
    level.comma_seen = false;
    level.if_state = .none;
    level.at_stmt_start = level.block;
    level.fn_decl = .none;
}

fn opensPayload(prev: Tag) bool {
    return switch (prev) {
        .r_paren, .equal_angle_bracket_right, .keyword_else, .keyword_catch, .keyword_errdefer => true,
        else => false,
    };
}

fn parenHead(prev: Tag, prev2: Tag, last_paren_head: ParenHead) ParenHead {
    return switch (prev) {
        .keyword_if => .cond_if,
        .keyword_while => .cond_while,
        .keyword_for => .cond_for,
        .colon => if ((prev2 == .r_paren or prev2 == .pipe) and last_paren_head == .cond_while) .while_continue else .other,
        .keyword_struct, .keyword_union, .keyword_enum => .container_arg,
        .keyword_switch => .switch_arg,
        else => .other,
    };
}

/// True when a `{` after `prev`, met after the parameters of a named function,
/// is not part of its return type: not a container, error set, anonymous
/// literal or switch body.
fn opensFnBody(prev: Tag, last_paren_head: ParenHead) bool {
    return switch (prev) {
        .keyword_struct, .keyword_union, .keyword_enum, .keyword_opaque, .keyword_error, .period => false,
        .r_paren => switch (last_paren_head) {
            .container_arg, .switch_arg => false,
            else => true,
        },
        else => true,
    };
}

/// True when the token before an operator or `[` completes an operand, so the
/// operator is binary (parsed in a loop) and the bracket is an index.
fn endsOperand(prev: Tag, prev2: Tag) bool {
    return switch (prev) {
        // An identifier right after `:` may be a label, which is followed by
        // a fresh expression.
        .identifier => prev2 != .colon,
        .number_literal, .string_literal, .char_literal, .period_asterisk => true,
        else => false,
    };
}

/// True when a `{` after `prev` cannot be an initializer list: no type
/// expression can end in `prev`, so the brace starts a block.
fn provesBlock(prev: Tag, prev2: Tag, last_paren_head: ParenHead) bool {
    return switch (prev) {
        .l_brace,
        .semicolon,
        .colon,
        .pipe,
        .equal,
        .equal_angle_bracket_right,
        .keyword_else,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_comptime,
        .keyword_nosuspend,
        .keyword_suspend,
        .keyword_orelse,
        .keyword_catch,
        .keyword_return,
        .keyword_try,
        .keyword_test,
        => true,
        .r_paren => switch (last_paren_head) {
            .cond_if, .cond_while, .cond_for, .while_continue => true,
            .other, .container_arg, .switch_arg => false,
        },
        .string_literal, .identifier => prev2 == .keyword_test,
        else => false,
    };
}

fn startsStatement(tag: Tag) bool {
    return switch (tag) {
        .identifier,
        .builtin,
        .keyword_const,
        .keyword_var,
        .keyword_fn,
        .keyword_pub,
        .keyword_test,
        .keyword_comptime,
        .keyword_if,
        .keyword_while,
        .keyword_for,
        .keyword_switch,
        .keyword_return,
        .keyword_break,
        .keyword_continue,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_try,
        .keyword_inline,
        .keyword_noinline,
        .keyword_export,
        .keyword_extern,
        .keyword_threadlocal,
        .keyword_nosuspend,
        .keyword_suspend,
        .keyword_resume,
        .keyword_unreachable,
        => true,
        else => false,
    };
}

/// Keywords whose statement form stays on the parser stack while a later
/// destructuring comma is consumed.
fn keepsStatementOpen(tag: Tag) bool {
    return switch (tag) {
        .keyword_while,
        .keyword_for,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_nosuspend,
        .keyword_suspend,
        .keyword_comptime,
        => true,
        else => false,
    };
}

fn tokenWeight(tag: Tag, prev: Tag, prev2: Tag) u32 {
    return switch (tag) {
        .keyword_while,
        .keyword_for,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_nosuspend,
        .keyword_suspend,
        .keyword_comptime,
        .keyword_return,
        .keyword_break,
        .keyword_continue,
        .keyword_resume,
        .keyword_fn,
        .keyword_switch,
        .keyword_asm,
        => heavy_units,
        .bang,
        .tilde,
        .arrow,
        .keyword_try,
        .keyword_anyframe,
        => light_units,
        .question_mark => if (prev == .period) 0 else light_units,
        .asterisk,
        .minus,
        .minus_percent,
        .ampersand,
        => if (endsOperand(prev, prev2)) 0 else light_units,
        else => 0,
    };
}
