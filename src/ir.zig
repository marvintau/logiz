//! ir.zig — Grammar IR: a grammar data model independent of the parse engine.
//!
//! This is the runnable version of the design/grammar_ir.zig sketch. Differences from the sketch:
//!   - Built at runtime by gramc in an arena, so strings are slices directly rather than a string pool;
//!   - The lexer has already been compiled to a DFA (see lexgen.zig); only the tables are stored here.
//! Convention: every Id is an index into a flat array.

const std = @import("std");

pub const ExprId = u32;
pub const RuleId = u32;
pub const PrattId = u32;
pub const HookId = u16;
/// Token kind. 0 = EOF, 1 = lexical error (unrecognized bytes). The rest are defined by the grammar.
pub const TokenKind = u16;
/// CST node kind. 0 = Error (produced during error recovery).
pub const NodeKind = u16;
/// Field name. 0 = no field name.
pub const FieldId = u16;

pub const tok_eof: TokenKind = 0;
pub const tok_lex_error: TokenKind = 1;
pub const node_error: NodeKind = 0;
pub const field_none: FieldId = 0;

/// A span inside expr_lists.
pub const Range = struct { start: u32, len: u32 };

/// A parse expression. Every PEG operator, plus the Pratt entry point.
pub const Expr = union(enum) {
    empty,
    any_token,
    token: TokenKind,
    rule: RuleId,
    seq: Range,
    choice: Range,
    star: ExprId,
    plus: ExprId,
    opt: ExprId,
    and_pred: ExprId,
    not_pred: ExprId,
    /// `^`: meaningful only inside a seq (recognized while the seq is evaluated); on its own it is equivalent to empty.
    cut,
    /// expect(e, "msg"): if e fails, that is a hard error.
    expect: struct { inner: ExprId, message: []const u8 },
    /// &{ hook(peek) } / !{ hook(peek) }
    hook: struct { hook: HookId, peek: u8, negate: bool },
    /// name:e
    field: struct { id: FieldId, inner: ExprId },
    /// `=> Kind`
    node: struct { kind: NodeKind, inner: ExprId },
    pratt: PrattId,
};

pub const Rule = struct {
    name: []const u8,
    body: ExprId,
    /// null = do not produce a node of its own (@inline, or every alternative wrote `=> Kind`).
    node_kind: ?NodeKind,
    memo: bool = false,
    elide: bool = false,
    label: ?[]const u8 = null,
    /// @recover(...): synchronization tokens. Entries with recover_consume[i] true (written 'x'+ in the DSL)
    /// are consumed into the Error node (e.g. ';' or 'endmodule'); the others only mean "stop in front of it"
    /// (e.g. the next 'module').
    recover: []const TokenKind = &.{},
    recover_consume: []const bool = &.{},
    /// Source location (line number in the .gram), used when gramc reports an error.
    line: u32 = 0,
};

pub const Assoc = enum { left, right, none };
pub const OpForm = enum { prefix, infix, postfix };

pub const OpEntry = struct {
    form: OpForm,
    /// Level, counted from 1; a larger level binds tighter.
    level: u16,
    assoc: Assoc,
    pattern: ExprId,
    node_kind: NodeKind,
};

pub const Pratt = struct {
    operand: ExprId,
    entries: []const OpEntry,
    /// @label of the owning rule: a missing operand is reported as "expected <label>"
    label: ?[]const u8 = null,
};

/// Binding power: left-associative (2k, 2k+1), right-associative (2k+1, 2k); prefix operand floor is 2k; postfix left = 2k.
pub fn infixBp(level: u16, assoc: Assoc) struct { left: u32, right: u32 } {
    const k: u32 = level;
    return switch (assoc) {
        .left, .none => .{ .left = 2 * k, .right = 2 * k + 1 },
        .right => .{ .left = 2 * k + 1, .right = 2 * k },
    };
}
pub fn prefixBp(level: u16) u32 {
    return 2 * @as(u32, level);
}
pub fn postfixBp(level: u16) u32 {
    return 2 * @as(u32, level);
}

/// DFA lexer tables (produced by lexgen.zig).
pub const LexTables = struct {
    /// trans[state * 256 + byte] = next state; dead = no transition.
    trans: []const u32,
    /// accept[state] = the token kind this state accepts; no_accept = not accepting.
    accept: []const TokenKind,
    /// skip[kind] = this token kind is trivia.
    skip: []const bool,
    /// Keyword table: look up the text of tokens whose kind is keyword_base. Sorted by text (binary search).
    /// A sorted slice is used instead of a hash table so the whole Grammar stays "pure data"
    /// and can be serialized to Zig source by gramc --emit-zig, then used at comptime.
    keywords: []const Keyword,
    keyword_base: ?TokenKind,

    pub const dead: u32 = std.math.maxInt(u32);
    pub const no_accept: TokenKind = std.math.maxInt(TokenKind);

    pub fn keywordKind(t: *const LexTables, text: []const u8) ?TokenKind {
        var lo: usize = 0;
        var hi: usize = t.keywords.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            switch (std.mem.order(u8, t.keywords[mid].text, text)) {
                .eq => return t.keywords[mid].kind,
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }
};

pub const Keyword = struct { text: []const u8, kind: TokenKind };

pub const Grammar = struct {
    name: []const u8,
    start: RuleId,
    exprs: []const Expr,
    lists: []const ExprId,
    rules: []const Rule,
    pratts: []const Pratt,
    hook_names: []const []const u8,

    /// Display names: EOF, Ident, 'module', '(' , …
    token_names: []const []const u8,
    node_names: []const []const u8,
    field_names: []const []const u8,

    lex: LexTables,
    /// Bracket pairs used for matching during error recovery (options.brackets).
    brackets: []const [2]TokenKind,
    memo_mode: MemoMode,

    /// Built-in Pratt field names.
    f_lhs: FieldId,
    f_rhs: FieldId,
    f_op: FieldId,
    f_operand: FieldId,

    pub const MemoMode = enum { none, annotated, all };

    pub fn list(g: *const Grammar, r: Range) []const ExprId {
        return g.lists[r.start..][0..r.len];
    }

    /// Look up a token kind by display name (for example "Ident" or "'typedef'").
    pub fn tokenKind(g: *const Grammar, name: []const u8) ?TokenKind {
        for (g.token_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        return null;
    }
    pub fn nodeKind(g: *const Grammar, name: []const u8) ?NodeKind {
        for (g.node_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        return null;
    }
    pub fn fieldId(g: *const Grammar, name: []const u8) ?FieldId {
        for (g.field_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        return null;
    }
};

test "binding powers" {
    // Unary (level 14) operand floor 28 > left 26 of ** (level 13) → -a ** b == (-a) ** b
    try std.testing.expect(prefixBp(14) > infixBp(13, .left).left);
    const l = infixBp(11, .left);
    try std.testing.expect(l.left < l.right);
    const r = infixBp(2, .right);
    try std.testing.expect(r.left > r.right);
}
