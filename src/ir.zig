//! ir.zig — Grammar IR：与解析引擎无关的文法数据模型。
//!
//! 这是 design/grammar_ir.zig 草图的"可运行版"。与草图的差别：
//!   - 运行时由 gramc 在 arena 里构建，所以字符串直接用切片，不再用字符串池；
//!   - 词法层已编译成 DFA（见 lexgen.zig），这里只存表。
//! 约定：所有 Id 都是扁平数组的下标。

const std = @import("std");

pub const ExprId = u32;
pub const RuleId = u32;
pub const PrattId = u32;
pub const HookId = u16;
/// token 种类。0 = EOF，1 = 词法错误（无法识别的字节）。其余由文法决定。
pub const TokenKind = u16;
/// CST 节点种类。0 = Error（错误恢复时产生）。
pub const NodeKind = u16;
/// 字段名。0 = 无字段名。
pub const FieldId = u16;

pub const tok_eof: TokenKind = 0;
pub const tok_lex_error: TokenKind = 1;
pub const node_error: NodeKind = 0;
pub const field_none: FieldId = 0;

/// expr_lists 里的一段。
pub const Range = struct { start: u32, len: u32 };

/// 解析表达式。PEG 的全部算子 + Pratt 入口。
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
    /// `^`：只在 seq 里有意义（seq 求值时识别），单独出现时等价于 empty。
    cut,
    /// expect(e, "msg")：e 失败即硬错误。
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
    /// null = 不产生自己的节点（@inline，或所有分支都写了 `=> Kind`）。
    node_kind: ?NodeKind,
    memo: bool = false,
    elide: bool = false,
    label: ?[]const u8 = null,
    /// @recover(...)：同步 token。recover_consume[i] 为 true（DSL 里写 'x'+）的会被吃进
    /// Error 节点（如 ';'、'endmodule'），否则只是"停在它前面"（如下一个 'module'）。
    recover: []const TokenKind = &.{},
    recover_consume: []const bool = &.{},
    /// 源码位置（.gram 里的行号），用于 gramc 报错。
    line: u32 = 0,
};

pub const Assoc = enum { left, right, none };
pub const OpForm = enum { prefix, infix, postfix };

pub const OpEntry = struct {
    form: OpForm,
    /// 1 起算的层级，越大越紧。
    level: u16,
    assoc: Assoc,
    pattern: ExprId,
    node_kind: NodeKind,
};

pub const Pratt = struct {
    operand: ExprId,
    entries: []const OpEntry,
    /// 所属规则的 @label：操作数缺失时报 "expected <label>"
    label: ?[]const u8 = null,
};

/// 绑定力：左结合 (2k, 2k+1)，右结合 (2k+1, 2k)；前缀操作数下限 2k；后缀 left = 2k。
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

/// DFA 词法表（由 lexgen.zig 生成）。
pub const LexTables = struct {
    /// trans[state * 256 + byte] = 下一个状态；dead = 无转移。
    trans: []const u32,
    /// accept[state] = 该状态接受的 token 种类；no_accept = 不接受。
    accept: []const TokenKind,
    /// skip[kind] = 这种 token 是 trivia。
    skip: []const bool,
    /// 关键字表：在 keyword_base 种类的 token 上查文本。按 text 排序（二分查找）。
    /// 用排好序的切片而不是哈希表，是为了让整个 Grammar 都是"纯数据"，
    /// 可以被 gramc --emit-zig 序列化成 Zig 源码、在 comptime 使用。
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

    /// 显示名：EOF、Ident、'module'、'(' ……
    token_names: []const []const u8,
    node_names: []const []const u8,
    field_names: []const []const u8,

    lex: LexTables,
    /// 错误恢复时用来配对的括号（options.brackets）。
    brackets: []const [2]TokenKind,
    memo_mode: MemoMode,

    /// Pratt 内置字段名。
    f_lhs: FieldId,
    f_rhs: FieldId,
    f_op: FieldId,
    f_operand: FieldId,

    pub const MemoMode = enum { none, annotated, all };

    pub fn list(g: *const Grammar, r: Range) []const ExprId {
        return g.lists[r.start..][0..r.len];
    }

    /// 按显示名找 token 种类（例如 "Ident"、"'typedef'"）。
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
    // 一元（level 14）的操作数下限 28 > ** (level 13) 的 left 26 → -a ** b == (-a) ** b
    try std.testing.expect(prefixBp(14) > infixBp(13, .left).left);
    const l = infixBp(11, .left);
    try std.testing.expect(l.left < l.right);
    const r = infixBp(2, .right);
    try std.testing.expect(r.left > r.right);
}
