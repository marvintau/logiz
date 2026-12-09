//! grammar_ir.zig — 文法 IR 的数据模型草图 (v0.1)
//!
//! 设计要点：
//!  1. 只有数据，没有解析逻辑。解释器、comptime 代码生成器、将来的 GLR 引擎都是它的"消费者"。
//!  2. 全部用 u32/u16 下标 + 扁平数组（arena 风格），不用指针：
//!     - 可以整块序列化成 .gir 二进制，也可以输出成 Zig 源码常量，在 comptime 里直接用；
//!     - 比较、哈希、diff 都很容易，便于测试"改一行文法，IR 只变一处"。
//!  3. 宏（comma_list）、fragment、keywords 表等"语法糖"在编译成 IR 时已经展开，IR 里不存在。
//!
//! 这是设计草图，不是最终 API；细节会随实现调整。

const std = @import("std");

// ───────────── 各种 ID（全部是"类型化的下标"，避免互相传错）─────────────

pub const StrId = enum(u32) { none = std.math.maxInt(u32), _ };
pub const ExprId = enum(u32) { _ };
pub const RuleId = enum(u32) { _ };
pub const PrattId = enum(u32) { _ };
pub const HookId = enum(u16) { _ };
/// 词法层产生的 token 种类。0 保留给 EOF。关键字/标点各占一个值。
pub const TokenKind = enum(u16) { eof = 0, _ };
/// CST 节点种类（ModuleDecl、BinaryExpr……）。0 保留给解析错误恢复时产生的 Error 节点。
pub const NodeKind = enum(u16) { error_node = 0, _ };
/// 字段名（name / ports / lhs ...）。0 = 无字段名。每个文法最多 255 个字段名。
pub const FieldId = enum(u8) { none = 0, _ };

/// 指向某个"下标数组"里的一段：[start, start+len)。
pub const Range = extern struct { start: u32, len: u32 };

// ───────────── 解析表达式（PEG 的所有算子）─────────────

pub const Expr = union(enum) {
    /// 匹配空串，永远成功。
    empty,
    /// 任意一个 token（不含 EOF）。
    any_token,
    /// 一个 token：关键字、标点或词法 token（Ident、IntLit ……）。
    token: TokenKind,
    /// "软关键字"：词法层是 Ident，但文本必须等于 text（只在某些位置才算关键字）。
    soft_keyword: struct { kind: TokenKind, text: StrId },
    /// 引用另一条规则。
    rule: RuleId,
    /// 序列 A B C。子表达式 id 放在 Grammar.expr_lists[range]。
    seq: Range,
    /// 有序选择 A / B / C。
    choice: Range,
    star: ExprId, // e*
    plus: ExprId, // e+
    opt: ExprId, //  e?
    and_pred: ExprId, // &e  肯定前瞻
    not_pred: ExprId, // !e  否定前瞻
    /// cut（^）：提交到当前规则里最内层 choice 的当前分支。见设计文档 §5.4。
    cut,
    /// expect(e, "msg")：e 失败 = 硬错误（抛出，不会被外层 `/` 吃掉），只有 @recover 能接住。
    expect: struct { inner: ExprId, message: StrId },
    /// 语义谓词 &{...} / !{...}。args 是 HookArg 的下标段。
    hook_pred: struct { hook: HookId, args: Range, negate: bool },
    /// name:e —— 给 e 产生的所有 CST 子节点/token 打上字段名。
    field: struct { id: FieldId, inner: ExprId },
    /// `=> Kind` 或规则默认节点：把 inner 匹配到的东西包成一个 CST 节点。
    node: struct { kind: NodeKind, inner: ExprId },
    /// 进入一张 Pratt 运算符表（见下）。
    pratt: PrattId,
};

pub const HookArg = union(enum) {
    /// 向前看第 n 个 token（peek = 0）。
    peek: u8,
    /// 同一序列里之前用 `name:` 捕获的那个 token。
    capture: FieldId,
};

// ───────────── 规则 ─────────────

pub const RuleFlags = packed struct(u8) {
    /// 这条规则的结果按 (规则, token 位置) 记忆化（packrat）。
    memo: bool = false,
    /// 不生成自己的 CST 节点，子节点并入父节点。
    inline_node: bool = false,
    /// 只有一个子"节点"（且没有 token）时，用子节点替换自己。
    elide_single: bool = false,
    _pad: u5 = 0,
};

pub const Rule = struct {
    name: StrId,
    body: ExprId,
    /// 规则默认产生的节点种类；inline 或所有分支都有 `=> K` 时为 null。
    node_kind: ?NodeKind,
    flags: RuleFlags,
    /// 错误信息里用的名字：expected <label>。none = 用 first-set 里的 token 名。
    label: StrId = .none,
    /// @recover(...) 的同步 token 集合（Grammar.token_lists 里的一段）。len=0 表示不做恢复。
    recover_sync: Range = .{ .start = 0, .len = 0 },
};

// ───────────── Pratt 运算符表 ─────────────

pub const Assoc = enum(u8) { left, right, none };
pub const OpForm = enum(u8) { prefix, infix, postfix };

pub const OpEntry = struct {
    form: OpForm,
    /// 运算符本体的 PEG 模式。普通运算符是单个 token；
    /// `?:` 是 `'?' mid:expr ':'`；`inside` 是 `'inside' '{' ... '}'`；`[...]` 是 select_suffix。
    pattern: ExprId,
    /// 产生的 CST 节点种类（BinaryExpr、UnaryExpr、ConditionalExpr ……）。
    node_kind: NodeKind,
    /// 预先算好的"首 token 集合"，Pratt 循环据此 O(1) 判断下一个 token 能不能是运算符。
    first: Range, // Grammar.token_lists
};

pub const Level = struct {
    assoc: Assoc,
    /// Grammar.pratt_entries 里的一段。
    entries: Range,
};

pub const Pratt = struct {
    name: StrId,
    /// 原子：primary 规则。
    operand: ExprId,
    /// 从低到高。levels[0] 优先级最低。
    levels: Range, // Grammar.pratt_levels
};

/// 绑定力（binding power）。数字越大结合越紧。level 从 1 开始计数。
///   左结合：  left = 2k,   right = 2k+1   → a-b-c 解析成 (a-b)-c
///   右结合：  left = 2k+1, right = 2k     → a?b:c?d:e 解析成 a?b:(c?d:e)
///   前缀：    只有 right（操作数最低绑定力）；后缀：只有 left。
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

// ───────────── 词法层 IR（编译成 DFA 之前的形态）─────────────

pub const LexKind = enum(u8) {
    skip, // trivia
    token, // 普通 token
};

pub const LexRule = struct {
    kind: LexKind,
    token: TokenKind, // skip 规则也占一个 TokenKind（用来标 trivia 种类）
    /// 字符级的正则子集，也是扁平表达式；编译器负责生成 DFA。
    pattern: ExprId,
};

pub const KeywordEntry = struct { text: StrId, kind: TokenKind };

pub const LexerSpec = struct {
    rules: []const LexRule,
    /// 在哪个 token 的匹配结果上做关键字查表（这里是 Ident）。
    keyword_base: TokenKind,
    keywords: []const KeywordEntry,
    /// 标点及其 TokenKind；编译器按长度降序排，保证最长匹配。
    puncts: []const KeywordEntry,
};

// ───────────── 钩子声明 ─────────────

pub const HookDecl = struct {
    name: StrId,
    arity: u8,
    /// 目前所有钩子都必须是纯函数（只依赖位置与不可变的宿主快照），
    /// 这样 memo 与回溯才是安全的。保留此字段，是为了将来区分"允许有副作用"的动作钩子。
    pure: bool = true,
};

// ───────────── 整份文法 ─────────────

pub const Grammar = struct {
    name: StrId,
    start: RuleId,

    // 扁平数组（所有 Range 都指向这些数组之一）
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

    /// 字符串池：StrId 是它的偏移，每个串以 \0 结尾。
    strings: []const u8,

    // 名字表（调试/错误信息/CST dump 用）
    token_names: []const StrId, // 下标 = TokenKind
    node_names: []const StrId, //  下标 = NodeKind
    field_names: []const StrId, // 下标 = FieldId

    pub fn expr(g: *const Grammar, id: ExprId) Expr {
        return g.exprs[@intFromEnum(id)];
    }
    pub fn list(g: *const Grammar, r: Range) []const ExprId {
        return g.expr_lists[r.start..][0..r.len];
    }
    pub fn rule(g: *const Grammar, id: RuleId) Rule {
        return g.rules[@intFromEnum(id)];
    }
    pub fn str(g: *const Grammar, id: StrId) []const u8 {
        if (id == .none) return "";
        const start = @intFromEnum(id);
        const end = std.mem.indexOfScalarPos(u8, g.strings, start, 0) orelse g.strings.len;
        return g.strings[start..end];
    }
};

test "binding power: left/right associativity and unary above **" {
    // `**` 在 level 12（左结合），一元运算符在 level 13。
    const pow = infixBindingPower(12, .left);
    const unary = prefixBindingPower(13);
    // -a ** b：一元的操作数最低绑定力(26) > ** 的 left(24)，所以 ** 不会被吞进一元的操作数 → (-a) ** b
    try std.testing.expect(unary > pow.left);
    // a - b - c：第二个 '-' 的 left(2k) < 第一个 '-' 的 right(2k+1) → 左结合
    const sub = infixBindingPower(10, .left);
    try std.testing.expect(sub.left < sub.right);
    // a ? b : c ? d : e：第二个 '?' 的 left(2k+1) >= 第一个的 right(2k) → 右结合
    const cond = infixBindingPower(2, .right);
    try std.testing.expect(cond.left >= cond.right);
}
