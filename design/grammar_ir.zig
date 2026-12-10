//! grammar_ir.zig — data-model sketch for the grammar IR (v0.1)
//!
//! Design points:
//!  1. Data only; there is no parse logic. The interpreter, the comptime code generator,
//!     and a future GLR engine are all "consumers" of it.
//!  2. Everything is u32/u16 indices plus flat arrays (arena style), with no pointers:
//!     - the whole IR can be serialized as a .gir binary, or emitted as Zig source constants
//!       and used directly at comptime;
//!     - comparison, hashing, and diff are all easy, which makes it practical to test that
//!       "changing one line of the grammar changes the IR in exactly one place".
//!  3. Syntactic sugar — macros (comma_list), fragments, the keywords table, and so on —
//!     is already expanded when the grammar is compiled to IR, so it does not exist in the IR.
//!
//! This is a design sketch, not the final API; details will shift as the implementation does.

const std = @import("std");

// ───────────── IDs (each one a "typed index", so they cannot be mixed up) ─────────────

pub const StrId = enum(u32) { none = std.math.maxInt(u32), _ };
pub const ExprId = enum(u32) { _ };
pub const RuleId = enum(u32) { _ };
pub const PrattId = enum(u32) { _ };
pub const HookId = enum(u16) { _ };
/// Token kind produced by the lexer. 0 is reserved for EOF. Each keyword and each punctuator gets its own value.
pub const TokenKind = enum(u16) { eof = 0, _ };
/// CST node kind (ModuleDecl, BinaryExpr, …). 0 is reserved for the Error node produced while recovering from a parse error.
pub const NodeKind = enum(u16) { error_node = 0, _ };
/// Field name (name / ports / lhs ...). 0 = no field name. A grammar has at most 255 field names.
pub const FieldId = enum(u8) { none = 0, _ };

/// A slice of some "index array": [start, start+len).
pub const Range = extern struct { start: u32, len: u32 };

// ───────────── Parse expressions (every PEG operator) ─────────────

pub const Expr = union(enum) {
    /// Match the empty string; always succeeds.
    empty,
    /// Any one token (not including EOF).
    any_token,
    /// One token: a keyword, a punctuator, or a lexer token (Ident, IntLit, …).
    token: TokenKind,
    /// A "soft keyword": the lexer sees an Ident, but the text must equal `text` (it counts as a keyword only in certain positions).
    soft_keyword: struct { kind: TokenKind, text: StrId },
    /// A reference to another rule.
    rule: RuleId,
    /// Sequence A B C. The child expression ids live in Grammar.expr_lists[range].
    seq: Range,
    /// Ordered choice A / B / C.
    choice: Range,
    star: ExprId, // e*
    plus: ExprId, // e+
    opt: ExprId, //  e?
    and_pred: ExprId, // &e  positive lookahead
    not_pred: ExprId, // !e  negative lookahead
    /// cut (^): commit to the current alternative of the innermost choice in the current rule. See design doc §5.4.
    cut,
    /// expect(e, "msg"): if e fails, that is a hard error (it is thrown and an outer `/` will not swallow it). Only @recover can catch it.
    expect: struct { inner: ExprId, message: StrId },
    /// Semantic predicate &{...} / !{...}. `args` is a slice of HookArg indices.
    hook_pred: struct { hook: HookId, args: Range, negate: bool },
    /// name:e — stamp a field name onto every CST child node and token that e produces.
    field: struct { id: FieldId, inner: ExprId },
    /// `=> Kind`, or the rule's default node: wrap whatever `inner` matched in a CST node.
    node: struct { kind: NodeKind, inner: ExprId },
    /// Enter a Pratt operator table (see below).
    pratt: PrattId,
};

pub const HookArg = union(enum) {
    /// Look ahead at the nth token (peek = 0).
    peek: u8,
    /// The token captured earlier in the same sequence with `name:`.
    capture: FieldId,
};

// ───────────── Rules ─────────────

pub const RuleFlags = packed struct(u8) {
    /// Memoize this rule's result by (rule, token position) (packrat).
    memo: bool = false,
    /// Do not build a CST node of its own; fold the children into the parent.
    inline_node: bool = false,
    /// When there is exactly one child "node" (and no tokens), replace this node with that child.
    elide_single: bool = false,
    _pad: u5 = 0,
};

pub const Rule = struct {
    name: StrId,
    body: ExprId,
    /// Node kind the rule produces by default; null when the rule is inline, or when every alternative has `=> K`.
    node_kind: ?NodeKind,
    flags: RuleFlags,
    /// Name used in error messages: expected <label>. none = use the token names from the first-set.
    label: StrId = .none,
    /// Sync-token set for @recover(...) (a slice of Grammar.token_lists). len = 0 means no recovery.
    recover_sync: Range = .{ .start = 0, .len = 0 },
};

// ───────────── Pratt operator tables ─────────────

pub const Assoc = enum(u8) { left, right, none };
pub const OpForm = enum(u8) { prefix, infix, postfix };

pub const OpEntry = struct {
    form: OpForm,
    /// PEG pattern for the operator itself. An ordinary operator is a single token;
    /// `?:` is `'?' mid:expr ':'`; `inside` is `'inside' '{' ... '}'`; `[...]` is select_suffix.
    pattern: ExprId,
    /// CST node kind produced (BinaryExpr, UnaryExpr, ConditionalExpr, …).
    node_kind: NodeKind,
    /// Precomputed "first-token set". The Pratt loop uses it to decide in O(1) whether the next token can start an operator.
    first: Range, // Grammar.token_lists
};

pub const Level = struct {
    assoc: Assoc,
    /// A slice of Grammar.pratt_entries.
    entries: Range,
};

pub const Pratt = struct {
    name: StrId,
    /// The atom: the primary rule.
    operand: ExprId,
    /// Low to high. levels[0] is the lowest precedence.
    levels: Range, // Grammar.pratt_levels
};

/// Binding power. A larger number binds more tightly. `level` is counted starting at 1.
///   Left-associative:  left = 2k,   right = 2k+1   → a-b-c parses as (a-b)-c
///   Right-associative: left = 2k+1, right = 2k     → a?b:c?d:e parses as a?b:(c?d:e)
///   Prefix:            right only (the operand's minimum binding power); postfix: left only.
pub const BindingPower = struct { left: u16, right: u16 };

pub fn infixBindingPower(level_1based: u16, assoc: Assoc) BindingPower {
    const k = level_1based;
    return switch (assoc) {
        .left, .none => .{ .left = 2 * k, .right = 2 * k + 1 },
        .right => .{ .left = 2 * k + 1, .right = 2 * k },
    };
}
pub fn prefixBindingPower(level_1based: u16) u16 {
    return 2 * level_1based;
}
pub fn postfixBindingPower(level_1based: u16) u16 {
    return 2 * level_1based;
}

// ───────────── Lexer IR (the form before it is compiled to a DFA) ─────────────

pub const LexKind = enum(u8) {
    skip, // trivia
    token, // ordinary token
};

pub const LexRule = struct {
    kind: LexKind,
    token: TokenKind, // a skip rule also occupies a TokenKind (used to tag the trivia kind)
    /// A character-level regular subset, also stored as a flat expression; the compiler builds the DFA.
    pattern: ExprId,
};

pub const KeywordEntry = struct { text: StrId, kind: TokenKind };

pub const LexerSpec = struct {
    rules: []const LexRule,
    /// Which token's match is used for the keyword lookup (here, Ident).
    keyword_base: TokenKind,
    keywords: []const KeywordEntry,
    /// Punctuators and their TokenKinds. The compiler sorts them by descending length so the longest match wins.
    puncts: []const KeywordEntry,
};

// ───────────── Hook declarations ─────────────

pub const HookDecl = struct {
    name: StrId,
    arity: u8,
    /// For now every hook must be a pure function (depending only on the position and an immutable host snapshot),
    /// so that memoization and backtracking stay safe. This field is kept so that later we can tell apart action hooks that are allowed to have side effects.
    pure: bool = true,
};

// ───────────── The grammar as a whole ─────────────

pub const Grammar = struct {
    name: StrId,
    start: RuleId,

    // Flat arrays (every Range points into one of these)
    exprs: []const Expr,
    expr_lists: []const ExprId,
    rules: []const Rule,
    hook_args: []const HookArg,
    hooks: []const HookDecl,
    token_lists: []const TokenKind,
    pratt_tables: []const Pratt,
    pratt_levels: []const Level,
    pratt_entries: []const OpEntry,

    lexer: LexerSpec,

    /// String pool: a StrId is an offset into it, and each string is terminated by \0.
    strings: []const u8,

    // Name tables (debugging, error messages, CST dumps)
    token_names: []const StrId, // index = TokenKind
    node_names: []const StrId, //  index = NodeKind
    field_names: []const StrId, // index = FieldId

    pub fn expr(g: *const Grammar, id: ExprId) Expr {
        return g.exprs[@backingInt(id)];
    }
    pub fn list(g: *const Grammar, r: Range) []const ExprId {
        return g.expr_lists[r.start..][0..r.len];
    }
    pub fn rule(g: *const Grammar, id: RuleId) Rule {
        return g.rules[@backingInt(id)];
    }
    pub fn str(g: *const Grammar, id: StrId) []const u8 {
        if (id == .none) return "";
        const start = @backingInt(id);
        const end = std.mem.indexOfScalarPos(u8, g.strings, start, 0) orelse g.strings.len;
        return g.strings[start..end];
    }
};

test "binding power: left/right associativity and unary above **" {
    // `**` is at level 12 (left-associative); unary operators are at level 13.
    const pow = infixBindingPower(12, .left);
    const unary = prefixBindingPower(13);
    // -a ** b: the unary operand's minimum binding power (26) > the left of ** (24), so ** is not swallowed into the unary operand → (-a) ** b
    try std.testing.expect(unary > pow.left);
    // a - b - c: the second '-' has left (2k) < the first '-'s right (2k+1) → left-associative
    const sub = infixBindingPower(10, .left);
    try std.testing.expect(sub.left < sub.right);
    // a ? b : c ? d : e: the second '?' has left (2k+1) >= the first's right (2k) → right-associative
    const cond = infixBindingPower(2, .right);
    try std.testing.expect(cond.left >= cond.right);
}
