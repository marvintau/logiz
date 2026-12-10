//! gramc.zig — Grammar compiler: compile a .gram file into Grammar IR.
//!
//!   .gram text ──(1) DSL parse──▶ DSL AST ──(2) lower / expand macros──▶ ir.Grammar
//!                                             └─(3) lexer section ──lexgen──▶ DFA
//!                                             └─(4) static checks: left recursion, empty loops
//!
//! Note: what is handwritten here is the parser for the *DSL itself* (the meta-grammar is fixed).
//! It contains no Verilog knowledge. Everything Verilog comes from the .gram file.

const std = @import("std");
const ir = @import("ir.zig");
const lexgen = @import("lexgen.zig");
const Re = lexgen.Re;
const CharSet = lexgen.CharSet;

pub const Error = error{ GrammarError, OutOfMemory };

/// A gramc error (only the first error is reported).
pub const Diag = struct {
    line: u32 = 0,
    col: u32 = 0,
    msg: []const u8 = "",
};

// ═══════════════════════════ DSL AST ═══════════════════════════

const PExpr = union(enum) {
    empty,
    seq: []const PExpr,
    choice: []const PExpr,
    star: *const PExpr,
    plus: *const PExpr,
    opt: *const PExpr,
    and_pred: *const PExpr,
    not_pred: *const PExpr,
    cut,
    lit: Named, // 'module'  "'("
    name: Named, // rule / lexer token / macro parameter / EOF
    call: struct { name: Named, args: []const PExpr },
    expect: struct { inner: *const PExpr, msg: []const u8 },
    field: struct { name: []const u8, inner: *const PExpr },
    node: struct { kind: []const u8, inner: *const PExpr },
    hook: struct { name: Named, arg: []const u8, negate: bool },
};
const Named = struct { text: []const u8, off: u32 };

const EntryDef = struct { form: ir.OpForm, ops: []const PExpr, kind: []const u8 };
const LevelDef = struct { assoc: ir.Assoc, entries: []const EntryDef };
const PrattDef = struct { operand: Named, levels: []const LevelDef };

const RuleDef = struct {
    name: []const u8,
    off: u32,
    body: PExpr = .empty,
    pratt: ?PrattDef = null,
    inline_: bool = false,
    memo: bool = false,
    elide: bool = false,
    label: ?[]const u8 = null,
    recover: []const Named = &.{},
    recover_consume: []const bool = &.{},
};
const MacroDef = struct { name: []const u8, params: []const []const u8, body: PExpr };

const LexKind = enum { skip, token, fragment };
const LexDef = struct { kind: LexKind, name: []const u8, re: Re, off: u32 };

const Ast = struct {
    name: []const u8 = "",
    options: std.StringHashMapUnmanaged(Named) = .empty,
    lex: std.ArrayList(LexDef) = .empty,
    keyword_base: ?Named = null,
    keywords: std.ArrayList(Named) = .empty,
    puncts: std.ArrayList(Named) = .empty,
    hooks: std.ArrayList([]const u8) = .empty,
    macros: std.ArrayList(MacroDef) = .empty,
    rules: std.ArrayList(RuleDef) = .empty,
};

// ═══════════════════════════ (1) DSL parser ═══════════════════════════

const P = struct {
    a: std.mem.Allocator,
    src: []const u8,
    pos: u32 = 0,
    diag: *Diag,

    fn fail(p: *P, off: u32, comptime fmt: []const u8, args: anytype) Error {
        const lc = lineCol(p.src, off);
        p.diag.* = .{ .line = lc[0], .col = lc[1], .msg = std.fmt.allocPrint(p.a, fmt, args) catch "out of memory" };
        return error.GrammarError;
    }

    fn ws(p: *P) void {
        while (p.pos < p.src.len) {
            const c = p.src[p.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                p.pos += 1;
            } else if (std.mem.startsWith(u8, p.src[p.pos..], "//")) {
                while (p.pos < p.src.len and p.src[p.pos] != '\n') p.pos += 1;
            } else if (std.mem.startsWith(u8, p.src[p.pos..], "/*")) {
                p.pos += 2;
                while (p.pos < p.src.len and !std.mem.startsWith(u8, p.src[p.pos..], "*/")) p.pos += 1;
                p.pos = @min(p.pos + 2, @as(u32, @intCast(p.src.len)));
            } else break;
        }
    }
    fn atEnd(p: *P) bool {
        p.ws();
        return p.pos >= p.src.len;
    }
    fn peek(p: *P) u8 {
        p.ws();
        return if (p.pos < p.src.len) p.src[p.pos] else 0;
    }
    fn startsWith(p: *P, s: []const u8) bool {
        p.ws();
        return std.mem.startsWith(u8, p.src[p.pos..], s);
    }
    fn eat(p: *P, s: []const u8) bool {
        if (!p.startsWith(s)) return false;
        p.pos += @intCast(s.len);
        return true;
    }
    fn need(p: *P, s: []const u8) Error!void {
        if (!p.eat(s)) return p.fail(p.pos, "expected '{s}'", .{s});
    }
    fn isIdStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_';
    }
    fn isId(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }
    fn ident(p: *P) Error![]const u8 {
        p.ws();
        const s = p.pos;
        if (p.pos >= p.src.len or !isIdStart(p.src[p.pos])) return p.fail(p.pos, "expected identifier", .{});
        while (p.pos < p.src.len and isId(p.src[p.pos])) p.pos += 1;
        return p.src[s..p.pos];
    }
    /// Consume a whole word (an identifier character must not follow it).
    fn eatWord(p: *P, w: []const u8) bool {
        p.ws();
        if (!std.mem.startsWith(u8, p.src[p.pos..], w)) return false;
        const e = p.pos + w.len;
        if (e < p.src.len and isId(p.src[e])) return false;
        p.pos = @intCast(e);
        return true;
    }
    fn needWord(p: *P, w: []const u8) Error!void {
        if (!p.eatWord(w)) return p.fail(p.pos, "expected '{s}'", .{w});
    }

    fn escape(p: *P) Error!u8 {
        // The backslash has already been consumed.
        if (p.pos >= p.src.len) return p.fail(p.pos, "unterminated escape", .{});
        const c = p.src[p.pos];
        p.pos += 1;
        return switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'f' => 0x0c,
            '0' => 0,
            'x' => blk: {
                if (p.pos + 2 > p.src.len) return p.fail(p.pos, "bad \\x escape", .{});
                const v = std.fmt.parseInt(u8, p.src[p.pos..][0..2], 16) catch return p.fail(p.pos, "bad \\x escape", .{});
                p.pos += 2;
                break :blk v;
            },
            else => c, // \\ \' \" \] \- \^ ...
        };
    }
    /// Parse '...' or "...", and return the unescaped contents.
    fn quoted(p: *P) Error![]const u8 {
        p.ws();
        const q = p.src[p.pos];
        const start = p.pos;
        p.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.pos >= p.src.len or p.src[p.pos] == '\n') return p.fail(start, "unterminated string", .{});
            const c = p.src[p.pos];
            p.pos += 1;
            if (c == q) break;
            if (c == '\\') try out.append(p.a, try p.escape()) else try out.append(p.a, c);
        }
        if (out.items.len == 0) return p.fail(start, "empty string", .{});
        return out.items;
    }
    fn isQuote(c: u8) bool {
        return c == '\'' or c == '"';
    }

    fn box(p: *P, e: PExpr) Error!*const PExpr {
        const b = try p.a.create(PExpr);
        b.* = e;
        return b;
    }
    fn boxRe(p: *P, e: Re) Error!*const Re {
        const b = try p.a.create(Re);
        b.* = e;
        return b;
    }

    // ── Top level ──
    fn file(p: *P, ast: *Ast) Error!void {
        try p.needWord("grammar");
        ast.name = try p.ident();
        try p.need(";");
        while (!p.atEnd()) {
            if (p.eatWord("options")) {
                try p.need("{");
                while (!p.eat("}")) {
                    const k = try p.ident();
                    try p.need("=");
                    p.ws();
                    const off = p.pos;
                    const v = if (isQuote(p.peek())) try p.quoted() else try p.ident();
                    try p.need(";");
                    try ast.options.put(p.a, k, .{ .text = v, .off = off });
                }
            } else if (p.eatWord("lexer")) {
                try p.lexerBlock(ast);
            } else if (p.eatWord("hooks")) {
                try p.need("{");
                while (!p.eat("}")) {
                    const name = try p.ident();
                    try p.need("(");
                    if (!p.eat(")")) {
                        _ = try p.ident(); // Parameter type (only Token for now).
                        try p.need(")");
                    }
                    try p.need("->");
                    _ = try p.ident(); // Return type (only bool for now).
                    try p.need(";");
                    try ast.hooks.append(p.a, name);
                }
            } else if (p.eatWord("macro")) {
                try ast.macros.append(p.a, try p.macroDef());
            } else if (p.eatWord("parser")) {
                try p.parserBlock(ast);
            } else return p.fail(p.pos, "expected 'options', 'lexer', 'hooks', 'macro' or 'parser'", .{});
        }
    }

    // ── Lexer section ──
    fn lexerBlock(p: *P, ast: *Ast) Error!void {
        try p.need("{");
        while (!p.eat("}")) {
            p.ws();
            const off = p.pos;
            if (p.eatWord("keywords")) {
                try p.needWord("on");
                p.ws();
                const boff = p.pos;
                ast.keyword_base = .{ .text = try p.ident(), .off = boff };
                try p.stringList(&ast.keywords);
            } else if (p.eatWord("punct")) {
                try p.stringList(&ast.puncts);
            } else {
                const kind: LexKind = if (p.eatWord("skip")) .skip else if (p.eatWord("token")) .token else if (p.eatWord("fragment")) .fragment else return p.fail(p.pos, "expected 'skip', 'token', 'fragment', 'keywords' or 'punct'", .{});
                const name = try p.ident();
                try p.need("=");
                const re = try p.reAlt();
                try p.need(";");
                try ast.lex.append(p.a, .{ .kind = kind, .name = name, .re = re, .off = off });
            }
        }
    }
    fn stringList(p: *P, out: *std.ArrayList(Named)) Error!void {
        try p.need("[");
        while (!p.eat("]")) {
            p.ws();
            const off = p.pos;
            if (!isQuote(p.peek())) return p.fail(p.pos, "expected string", .{});
            try out.append(p.a, .{ .text = try p.quoted(), .off = off });
        }
    }
    fn reAlt(p: *P) Error!Re {
        var alts: std.ArrayList(Re) = .empty;
        try alts.append(p.a, try p.reSeq());
        while (p.eat("|")) try alts.append(p.a, try p.reSeq());
        return if (alts.items.len == 1) alts.items[0] else .{ .alt = alts.items };
    }
    fn reSeq(p: *P) Error!Re {
        var items: std.ArrayList(Re) = .empty;
        while (true) {
            const c = p.peek();
            if (c == '|' or c == ')' or c == ';' or c == 0) break;
            var atom = try p.reAtom();
            while (true) {
                // Note: box the old value before assigning, to avoid a result-location alias on `atom = .{ .star = box(atom) }`.
                if (p.eat("*")) {
                    const b = try p.boxRe(atom);
                    atom = .{ .star = b };
                } else if (p.eat("+")) {
                    const b = try p.boxRe(atom);
                    atom = .{ .plus = b };
                } else if (p.eat("?")) {
                    const b = try p.boxRe(atom);
                    atom = .{ .opt = b };
                } else break;
            }
            try items.append(p.a, atom);
        }
        if (items.items.len == 0) return p.fail(p.pos, "empty regular expression", .{});
        return if (items.items.len == 1) items.items[0] else .{ .seq = items.items };
    }
    fn reAtom(p: *P) Error!Re {
        const c = p.peek();
        if (isQuote(c)) return .{ .lit = try p.quoted() };
        if (c == '.') {
            p.pos += 1;
            return .any;
        }
        if (c == '(') {
            p.pos += 1;
            const r = try p.reAlt();
            try p.need(")");
            return r;
        }
        if (c == '[') return p.reClass();
        if (isIdStart(c)) return .{ .ref = try p.ident() };
        return p.fail(p.pos, "unexpected '{c}' in regular expression", .{c});
    }
    fn reClass(p: *P) Error!Re {
        const start = p.pos;
        p.pos += 1; // '['
        var set = CharSet.empty;
        var negate = false;
        if (p.pos < p.src.len and p.src[p.pos] == '^') {
            negate = true;
            p.pos += 1;
        }
        while (true) {
            if (p.pos >= p.src.len or p.src[p.pos] == '\n') return p.fail(start, "unterminated character class", .{});
            if (p.src[p.pos] == ']') {
                p.pos += 1;
                break;
            }
            const lo = try p.classChar();
            if (p.pos + 1 < p.src.len and p.src[p.pos] == '-' and p.src[p.pos + 1] != ']') {
                p.pos += 1;
                const hi = try p.classChar();
                if (hi < lo) return p.fail(start, "bad range in character class", .{});
                for (lo..@as(usize, hi) + 1) |x| set.set(x);
            } else set.set(lo);
        }
        if (negate) set.toggleAll();
        const b = try p.a.create(CharSet);
        b.* = set;
        return .{ .class = b };
    }
    fn classChar(p: *P) Error!u8 {
        const c = p.src[p.pos];
        p.pos += 1;
        return if (c == '\\') p.escape() else c;
    }

    // ── Parser section ──
    fn macroDef(p: *P) Error!MacroDef {
        const name = try p.ident();
        try p.need("(");
        var params: std.ArrayList([]const u8) = .empty;
        while (true) {
            try params.append(p.a, try p.ident());
            if (!p.eat(",")) break;
        }
        try p.need(")");
        try p.need("<-");
        const body = try p.choice();
        try p.need(";");
        return .{ .name = name, .params = params.items, .body = body };
    }

    fn parserBlock(p: *P, ast: *Ast) Error!void {
        try p.need("{");
        while (!p.eat("}")) {
            p.ws();
            var r: RuleDef = .{ .name = "", .off = p.pos };
            while (p.eat("@")) {
                const attr = try p.ident();
                if (std.mem.eql(u8, attr, "inline")) r.inline_ = true else if (std.mem.eql(u8, attr, "memo")) r.memo = true else if (std.mem.eql(u8, attr, "elide")) r.elide = true else if (std.mem.eql(u8, attr, "label")) {
                    try p.need("(");
                    r.label = try p.quoted();
                    try p.need(")");
                } else if (std.mem.eql(u8, attr, "recover")) {
                    try p.need("(");
                    // @recover('end'+, ';'+, 'module'): a sync token marked + is consumed into the Error node;
                    // one without + only means "stop in front of it" (left for an outer rule).
                    var toks: std.ArrayList(Named) = .empty;
                    var consume: std.ArrayList(bool) = .empty;
                    while (true) {
                        p.ws();
                        const off = p.pos;
                        try toks.append(p.a, .{ .text = try p.quoted(), .off = off });
                        try consume.append(p.a, p.eat("+"));
                        if (!p.eat(",")) break;
                    }
                    try p.need(")");
                    r.recover = toks.items;
                    r.recover_consume = consume.items;
                } else return p.fail(p.pos, "unknown attribute '@{s}'", .{attr});
            }
            if (p.eatWord("macro")) {
                try ast.macros.append(p.a, try p.macroDef());
                continue;
            }
            p.ws();
            r.off = p.pos;
            if (p.eatWord("pratt")) {
                r.name = try p.ident();
                r.pratt = try p.prattDef();
            } else {
                r.name = try p.ident();
                try p.need("<-");
                r.body = try p.choice();
                try p.need(";");
            }
            try ast.rules.append(p.a, r);
        }
    }

    fn prattDef(p: *P) Error!PrattDef {
        try p.need("(");
        try p.needWord("operand");
        try p.need("=");
        p.ws();
        const off = p.pos;
        const operand: Named = .{ .text = try p.ident(), .off = off };
        try p.need(")");
        try p.need("{");
        var levels: std.ArrayList(LevelDef) = .empty;
        while (!p.eat("}")) {
            try p.needWord("level");
            const assoc: ir.Assoc = if (p.eatWord("left")) .left else if (p.eatWord("right")) .right else if (p.eatWord("none")) .none else .left;
            try p.need("{");
            var entries: std.ArrayList(EntryDef) = .empty;
            while (!p.eat("}")) {
                const form: ir.OpForm = if (p.eatWord("prefix")) .prefix else if (p.eatWord("infix")) .infix else if (p.eatWord("postfix")) .postfix else return p.fail(p.pos, "expected 'prefix', 'infix' or 'postfix'", .{});
                var ops: std.ArrayList(PExpr) = .empty;
                while (true) {
                    const c = p.peek();
                    if (isQuote(c)) {
                        p.ws();
                        const o = p.pos;
                        try ops.append(p.a, .{ .lit = .{ .text = try p.quoted(), .off = o } });
                    } else if (c == '{') {
                        p.pos += 1;
                        try ops.append(p.a, try p.choice());
                        try p.need("}");
                    } else break;
                }
                if (ops.items.len == 0) return p.fail(p.pos, "expected operator token or {{ pattern }}", .{});
                try p.need("=>");
                const kind = try p.ident();
                try entries.append(p.a, .{ .form = form, .ops = ops.items, .kind = kind });
            }
            try levels.append(p.a, .{ .assoc = assoc, .entries = entries.items });
        }
        return .{ .operand = operand, .levels = levels.items };
    }

    /// choice := seq ('=>' Kind)? ('/' seq ('=>' Kind)?)*
    fn choice(p: *P) Error!PExpr {
        var alts: std.ArrayList(PExpr) = .empty;
        while (true) {
            var s = try p.seq();
            if (p.eat("=>")) {
                const kind = try p.ident();
                const b = try p.box(s);
                s = .{ .node = .{ .kind = kind, .inner = b } };
            }
            try alts.append(p.a, s);
            if (!p.eat("/")) break;
        }
        return if (alts.items.len == 1) alts.items[0] else .{ .choice = alts.items };
    }
    fn seq(p: *P) Error!PExpr {
        var items: std.ArrayList(PExpr) = .empty;
        while (true) {
            if (p.startsWith("=>")) break;
            const c = p.peek();
            if (c == '/' or c == ';' or c == ')' or c == '}' or c == ',' or c == 0) break;
            try items.append(p.a, try p.prefixed());
        }
        if (items.items.len == 0) return .empty;
        return if (items.items.len == 1) items.items[0] else .{ .seq = items.items };
    }
    fn prefixed(p: *P) Error!PExpr {
        if (p.startsWith("&{") or p.startsWith("!{")) {
            const negate = p.src[p.pos] == '!';
            p.pos += 2;
            p.ws();
            const off = p.pos;
            const name = try p.ident();
            try p.need("(");
            const arg = try p.ident();
            try p.need(")");
            try p.need("}");
            return .{ .hook = .{ .name = .{ .text = name, .off = off }, .arg = arg, .negate = negate } };
        }
        if (p.eat("&")) return .{ .and_pred = try p.box(try p.suffixed()) };
        if (p.eat("!")) return .{ .not_pred = try p.box(try p.suffixed()) };
        if (p.eat("^")) return .cut;
        return p.suffixed();
    }
    fn suffixed(p: *P) Error!PExpr {
        var e = try p.primary();
        while (true) {
            // Same as above: box first, then assign.
            if (p.eat("*")) {
                const b = try p.box(e);
                e = .{ .star = b };
            } else if (p.eat("+")) {
                const b = try p.box(e);
                e = .{ .plus = b };
            } else if (p.eat("?")) {
                const b = try p.box(e);
                e = .{ .opt = b };
            } else break;
        }
        return e;
    }
    fn primary(p: *P) Error!PExpr {
        const c = p.peek();
        const off = p.pos;
        if (c == '(') {
            p.pos += 1;
            const e = try p.choice();
            try p.need(")");
            return e;
        }
        if (isQuote(c)) return .{ .lit = .{ .text = try p.quoted(), .off = off } };
        if (isIdStart(c)) {
            const name = try p.ident();
            // name:e — the colon must be flush against the name
            if (p.pos < p.src.len and p.src[p.pos] == ':') {
                p.pos += 1;
                return .{ .field = .{ .name = name, .inner = try p.box(try p.suffixed()) } };
            }
            // f(args) — the parenthesis must be flush against the name, or `x ( ',' x )*` would be mistaken for a call
            if (p.pos < p.src.len and p.src[p.pos] == '(') {
                p.pos += 1;
                if (std.mem.eql(u8, name, "expect")) {
                    const inner = try p.choice();
                    try p.need(",");
                    p.ws();
                    const msg = try p.quoted();
                    try p.need(")");
                    return .{ .expect = .{ .inner = try p.box(inner), .msg = msg } };
                }
                var args: std.ArrayList(PExpr) = .empty;
                while (true) {
                    try args.append(p.a, try p.choice());
                    if (!p.eat(",")) break;
                }
                try p.need(")");
                return .{ .call = .{ .name = .{ .text = name, .off = off }, .args = args.items } };
            }
            return .{ .name = .{ .text = name, .off = off } };
        }
        return p.fail(p.pos, "unexpected character '{c}' in parsing expression", .{c});
    }
};

fn lineCol(src: []const u8, off: u32) [2]u32 {
    var line: u32 = 1;
    var col: u32 = 1;
    for (src[0..@min(off, src.len)]) |ch| {
        if (ch == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ line, col };
}

// ═══════════════════════════ (2) Lowering to IR ═══════════════════════════

const Env = struct {
    names: []const []const u8,
    args: []const PExpr,
    parent: ?*const Env,
};

const Interner = struct {
    names: std.ArrayList([]const u8) = .empty,
    map: std.StringHashMapUnmanaged(u16) = .empty,
    fn get(self: *Interner, a: std.mem.Allocator, s: []const u8) !u16 {
        if (self.map.get(s)) |id| return id;
        const id: u16 = @intCast(self.names.items.len);
        try self.names.append(a, s);
        try self.map.put(a, s, id);
        return id;
    }
};

const L = struct {
    a: std.mem.Allocator,
    src: []const u8,
    diag: *Diag,
    ast: *const Ast,
    exprs: std.ArrayList(ir.Expr) = .empty,
    lists: std.ArrayList(ir.ExprId) = .empty,
    pratts: std.ArrayList(ir.Pratt) = .empty,
    token_names: std.ArrayList([]const u8) = .empty,
    /// Literals such as 'module' / '(' → token
    lit_map: std.StringHashMapUnmanaged(ir.TokenKind) = .empty,
    /// Lexer token names such as Ident / IntLit → token
    tok_map: std.StringHashMapUnmanaged(ir.TokenKind) = .empty,
    rule_map: std.StringHashMapUnmanaged(ir.RuleId) = .empty,
    macro_map: std.StringHashMapUnmanaged(*const MacroDef) = .empty,
    hook_map: std.StringHashMapUnmanaged(ir.HookId) = .empty,
    nodes: Interner = .{},
    fields: Interner = .{},
    depth: u32 = 0,

    fn fail(l: *L, off: u32, comptime fmt: []const u8, args: anytype) Error {
        const lc = lineCol(l.src, off);
        l.diag.* = .{ .line = lc[0], .col = lc[1], .msg = std.fmt.allocPrint(l.a, fmt, args) catch "out of memory" };
        return error.GrammarError;
    }
    fn push(l: *L, e: ir.Expr) !ir.ExprId {
        try l.exprs.append(l.a, e);
        return @intCast(l.exprs.items.len - 1);
    }
    fn lowerList(l: *L, items: []const PExpr, env: ?*const Env) Error!ir.Range {
        // Lower children first (they append their own spans to lists), then append this span in one go.
        const ids = try l.a.alloc(ir.ExprId, items.len);
        for (items, ids) |it, *id| id.* = try l.lower(it, env);
        const start: u32 = @intCast(l.lists.items.len);
        try l.lists.appendSlice(l.a, ids);
        return .{ .start = start, .len = @intCast(ids.len) };
    }
    fn litKind(l: *L, n: Named) Error!ir.TokenKind {
        return l.lit_map.get(n.text) orelse l.fail(n.off, "unknown token literal '{s}' (not declared in lexer keywords/punct)", .{n.text});
    }

    fn lower(l: *L, e: PExpr, env: ?*const Env) Error!ir.ExprId {
        switch (e) {
            .empty => return l.push(.empty),
            .cut => return l.push(.cut),
            .seq => |items| return l.push(.{ .seq = try l.lowerList(items, env) }),
            .choice => |items| return l.push(.{ .choice = try l.lowerList(items, env) }),
            .star => |x| return l.push(.{ .star = try l.lower(x.*, env) }),
            .plus => |x| return l.push(.{ .plus = try l.lower(x.*, env) }),
            .opt => |x| return l.push(.{ .opt = try l.lower(x.*, env) }),
            .and_pred => |x| return l.push(.{ .and_pred = try l.lower(x.*, env) }),
            .not_pred => |x| return l.push(.{ .not_pred = try l.lower(x.*, env) }),
            .lit => |n| return l.push(.{ .token = try l.litKind(n) }),
            .name => |n| {
                // Macro parameters take priority (lower the actual argument in the environment that defined it).
                var cur = env;
                while (cur) |en| : (cur = en.parent) {
                    for (en.names, 0..) |pn, i| if (std.mem.eql(u8, pn, n.text)) return l.lower(en.args[i], en.parent);
                }
                if (std.mem.eql(u8, n.text, "EOF")) return l.push(.{ .token = ir.tok_eof });
                if (l.tok_map.get(n.text)) |k| return l.push(.{ .token = k });
                if (l.rule_map.get(n.text)) |r| return l.push(.{ .rule = r });
                return l.fail(n.off, "undefined rule or token '{s}'", .{n.text});
            },
            .call => |c| {
                const m = l.macro_map.get(c.name.text) orelse return l.fail(c.name.off, "unknown macro '{s}'", .{c.name.text});
                if (m.params.len != c.args.len) return l.fail(c.name.off, "macro '{s}' takes {d} argument(s), got {d}", .{ m.name, m.params.len, c.args.len });
                l.depth += 1;
                defer l.depth -= 1;
                if (l.depth > 32) return l.fail(c.name.off, "macro expansion too deep (recursive macro?)", .{});
                const new_env: Env = .{ .names = m.params, .args = c.args, .parent = env };
                return l.lower(m.body, &new_env);
            },
            .expect => |x| return l.push(.{ .expect = .{ .inner = try l.lower(x.inner.*, env), .message = x.msg } }),
            .field => |f| {
                const id = try l.fields.get(l.a, f.name);
                return l.push(.{ .field = .{ .id = id, .inner = try l.lower(f.inner.*, env) } });
            },
            .node => |nd| {
                const k = try l.nodes.get(l.a, nd.kind);
                return l.push(.{ .node = .{ .kind = k, .inner = try l.lower(nd.inner.*, env) } });
            },
            .hook => |h| {
                const id = l.hook_map.get(h.name.text) orelse return l.fail(h.name.off, "undeclared hook '{s}'", .{h.name.text});
                if (!std.mem.eql(u8, h.arg, "peek")) return l.fail(h.name.off, "hook argument must be 'peek' (captures are not implemented yet)", .{});
                return l.push(.{ .hook = .{ .hook = id, .peek = 0, .negate = h.negate } });
            },
        }
    }
};

fn camelCase(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var up = true;
    for (s) |c| {
        if (c == '_') {
            up = true;
            continue;
        }
        try out.append(a, if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
    return out.items;
}

/// Whether a rule does not produce a node of its own: every top-level alternative is written as `=> Kind`.
fn allAltsAnnotated(e: PExpr) bool {
    return switch (e) {
        .node => true,
        .choice => |alts| blk: {
            for (alts) |x| if (x != .node) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

// ═══════════════════════════ Entry point ═══════════════════════════

pub fn compile(a: std.mem.Allocator, src: []const u8, diag: *Diag) Error!ir.Grammar {
    var ast: Ast = .{};
    var p: P = .{ .a = a, .src = src, .diag = diag };
    try p.file(&ast);

    var l: L = .{ .a = a, .src = src, .diag = diag, .ast = &ast };
    _ = try l.nodes.get(a, "Error"); // NodeKind 0
    _ = try l.fields.get(a, ""); //     FieldId 0
    const f_lhs = try l.fields.get(a, "lhs");
    const f_rhs = try l.fields.get(a, "rhs");
    const f_op = try l.fields.get(a, "op");
    const f_operand = try l.fields.get(a, "operand");

    // ── Token kind numbering: EOF, <invalid>, lexer rules, keywords, punctuation ──
    try l.token_names.append(a, "EOF");
    try l.token_names.append(a, "<invalid>");
    var skip_list: std.ArrayList(bool) = .empty;
    try skip_list.appendSlice(a, &.{ false, false });
    var specs: std.ArrayList(lexgen.LexRuleSpec) = .empty;
    var fragments: std.StringHashMapUnmanaged(Re) = .empty;
    for (ast.lex.items) |d| {
        if (d.kind == .fragment) {
            try fragments.put(a, d.name, d.re);
            continue;
        }
        if (l.tok_map.contains(d.name)) return l.fail(d.off, "duplicate lexer rule '{s}'", .{d.name});
        const k: ir.TokenKind = @intCast(l.token_names.items.len);
        try l.token_names.append(a, d.name);
        try skip_list.append(a, d.kind == .skip);
        try l.tok_map.put(a, d.name, k);
        try specs.append(a, .{ .name = d.name, .kind = k, .re = d.re });
    }
    var keywords: std.ArrayList(ir.Keyword) = .empty;
    for (ast.keywords.items) |kw| {
        if (l.lit_map.contains(kw.text)) return l.fail(kw.off, "duplicate keyword '{s}'", .{kw.text});
        const k: ir.TokenKind = @intCast(l.token_names.items.len);
        try l.token_names.append(a, try std.fmt.allocPrint(a, "'{s}'", .{kw.text}));
        try skip_list.append(a, false);
        try l.lit_map.put(a, kw.text, k);
        try keywords.append(a, .{ .text = kw.text, .kind = k });
    }
    std.mem.sort(ir.Keyword, keywords.items, {}, struct {
        fn lt(_: void, x: ir.Keyword, y: ir.Keyword) bool {
            return std.mem.order(u8, x.text, y.text) == .lt;
        }
    }.lt);
    for (ast.puncts.items) |pu| {
        if (l.lit_map.contains(pu.text)) return l.fail(pu.off, "duplicate punctuation '{s}'", .{pu.text});
        const k: ir.TokenKind = @intCast(l.token_names.items.len);
        try l.token_names.append(a, try std.fmt.allocPrint(a, "'{s}'", .{pu.text}));
        try skip_list.append(a, false);
        try l.lit_map.put(a, pu.text, k);
        try specs.append(a, .{ .name = pu.text, .kind = k, .re = .{ .lit = pu.text } });
    }
    var keyword_base: ?ir.TokenKind = null;
    if (ast.keyword_base) |kb| {
        keyword_base = l.tok_map.get(kb.text) orelse return l.fail(kb.off, "keywords: unknown base token '{s}'", .{kb.text});
    }

    // ── (3) DFA ──
    var bad: []const u8 = "";
    const dfa = lexgen.buildDFA(a, specs.items, &fragments, &bad) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UndefinedFragment => return l.fail(0, "lexer: undefined fragment '{s}'", .{bad}),
        error.FragmentTooDeep => return l.fail(0, "lexer: fragment '{s}' is recursive", .{bad}),
        error.EmptyToken => return l.fail(0, "lexer: some token rule can match the empty string", .{}),
    };

    // ── Hooks, macros, rule names ──
    for (ast.hooks.items, 0..) |h, i| try l.hook_map.put(a, h, @intCast(i));
    for (ast.macros.items) |*m| try l.macro_map.put(a, m.name, m);
    for (ast.rules.items, 0..) |r, i| {
        if (l.rule_map.contains(r.name)) return l.fail(r.off, "duplicate rule '{s}'", .{r.name});
        try l.rule_map.put(a, r.name, @intCast(i));
    }
    if (ast.rules.items.len == 0) return l.fail(0, "grammar has no rules", .{});

    // ── Lower rule bodies ──
    const rules = try a.alloc(ir.Rule, ast.rules.items.len);
    for (ast.rules.items, rules) |rd, *r| {
        var recover = try a.alloc(ir.TokenKind, rd.recover.len);
        for (rd.recover, 0..) |t, i| recover[i] = try l.litKind(t);
        if (rd.pratt) |pd| {
            var entries: std.ArrayList(ir.OpEntry) = .empty;
            for (pd.levels, 1..) |lv, level| for (lv.entries) |en| {
                const kind = try l.nodes.get(a, en.kind);
                for (en.ops) |op| try entries.append(a, .{
                    .form = en.form,
                    .level = @intCast(level),
                    .assoc = lv.assoc,
                    .pattern = try l.lower(op, null),
                    .node_kind = kind,
                });
            };
            const operand = try l.lower(.{ .name = pd.operand }, null);
            try l.pratts.append(a, .{ .operand = operand, .entries = entries.items, .label = rd.label });
            const body = try l.push(.{ .pratt = @intCast(l.pratts.items.len - 1) });
            r.* = .{ .name = rd.name, .body = body, .node_kind = null, .memo = rd.memo, .elide = rd.elide, .label = rd.label, .recover = recover, .recover_consume = rd.recover_consume, .line = lineCol(src, rd.off)[0] };
        } else {
            const own_node = !rd.inline_ and !allAltsAnnotated(rd.body);
            const kind: ?ir.NodeKind = if (own_node) try l.nodes.get(a, try camelCase(a, rd.name)) else null;
            const body = try l.lower(rd.body, null);
            r.* = .{ .name = rd.name, .body = body, .node_kind = kind, .memo = rd.memo, .elide = rd.elide, .label = rd.label, .recover = recover, .recover_consume = rd.recover_consume, .line = lineCol(src, rd.off)[0] };
        }
    }

    // ── Options ──
    var start: ir.RuleId = 0;
    if (ast.options.get("start")) |s| start = l.rule_map.get(s.text) orelse return l.fail(s.off, "start rule '{s}' not defined", .{s.text});
    var memo_mode: ir.Grammar.MemoMode = .annotated;
    if (ast.options.get("memo")) |m| memo_mode = std.meta.stringToEnum(ir.Grammar.MemoMode, m.text) orelse return l.fail(m.off, "memo must be none, annotated or all", .{});
    var brackets: std.ArrayList([2]ir.TokenKind) = .empty;
    if (ast.options.get("brackets")) |b| {
        var it = std.mem.tokenizeScalar(u8, b.text, ' ');
        while (it.next()) |open| {
            const close = it.next() orelse return l.fail(b.off, "brackets must come in pairs", .{});
            const o = l.lit_map.get(open) orelse return l.fail(b.off, "brackets: unknown token '{s}'", .{open});
            const c = l.lit_map.get(close) orelse return l.fail(b.off, "brackets: unknown token '{s}'", .{close});
            try brackets.append(a, .{ o, c });
        }
    }

    const g: ir.Grammar = .{
        .name = ast.name,
        .start = start,
        .exprs = l.exprs.items,
        .lists = l.lists.items,
        .rules = rules,
        .pratts = l.pratts.items,
        .hook_names = ast.hooks.items,
        .token_names = l.token_names.items,
        .node_names = l.nodes.names.items,
        .field_names = l.fields.names.items,
        .lex = .{ .trans = dfa.trans, .accept = dfa.accept, .skip = skip_list.items, .keywords = keywords.items, .keyword_base = keyword_base },
        .brackets = brackets.items,
        .memo_mode = memo_mode,
        .f_lhs = f_lhs,
        .f_rhs = f_rhs,
        .f_op = f_op,
        .f_operand = f_operand,
    };

    // ── (4) Static checks ──
    try check(a, &g, diag);
    return g;
}

// ═══════════════════════════ (4) Static checks ═══════════════════════════

const Checker = struct {
    g: *const ir.Grammar,
    nullable: []bool,

    fn isNullable(c: *const Checker, e: ir.ExprId) bool {
        return switch (c.g.exprs[e]) {
            .empty, .cut, .and_pred, .not_pred, .hook, .star, .opt => true,
            .token, .any_token => false,
            .rule => |r| c.nullable[r],
            .seq => |rg| blk: {
                for (c.g.list(rg)) |x| if (!c.isNullable(x)) break :blk false;
                break :blk true;
            },
            .choice => |rg| blk: {
                for (c.g.list(rg)) |x| if (c.isNullable(x)) break :blk true;
                break :blk false;
            },
            .plus => |x| c.isNullable(x),
            .expect => |x| c.isNullable(x.inner),
            .field => |x| c.isNullable(x.inner),
            .node => |x| c.isNullable(x.inner),
            .pratt => |pid| c.isNullable(c.g.pratts[pid].operand),
        };
    }

    /// Rules that may be called at the same input position (the source of left recursion).
    fn leftRefs(c: *const Checker, a: std.mem.Allocator, e: ir.ExprId, out: *std.ArrayList(ir.RuleId)) !void {
        switch (c.g.exprs[e]) {
            .rule => |r| try out.append(a, r),
            .seq => |rg| for (c.g.list(rg)) |x| {
                try c.leftRefs(a, x, out);
                if (!c.isNullable(x)) break;
            },
            .choice => |rg| for (c.g.list(rg)) |x| try c.leftRefs(a, x, out),
            .star, .plus, .opt, .and_pred, .not_pred => |x| try c.leftRefs(a, x, out),
            .expect => |x| try c.leftRefs(a, x.inner, out),
            .field => |x| try c.leftRefs(a, x.inner, out),
            .node => |x| try c.leftRefs(a, x.inner, out),
            .pratt => |pid| {
                const pt = c.g.pratts[pid];
                try c.leftRefs(a, pt.operand, out);
                for (pt.entries) |en| if (en.form == .prefix) try c.leftRefs(a, en.pattern, out);
            },
            else => {},
        }
    }
};

fn check(a: std.mem.Allocator, g: *const ir.Grammar, diag: *Diag) Error!void {
    var c: Checker = .{ .g = g, .nullable = try a.alloc(bool, g.rules.len) };
    @memset(c.nullable, false);
    // Nullability: fixed-point iteration
    var changed = true;
    while (changed) {
        changed = false;
        for (g.rules, 0..) |r, i| if (!c.nullable[i] and c.isNullable(r.body)) {
            c.nullable[i] = true;
            changed = true;
        };
    }
    // Empty loop: the body of e* / e+ can match the empty string → infinite loop
    for (g.exprs) |e| switch (e) {
        .star, .plus => |x| if (c.isNullable(x)) {
            for (g.rules) |r| if (exprContains(g, r.body, x)) {
                diag.* = .{ .line = r.line, .msg = try std.fmt.allocPrint(a, "rule '{s}': repetition body can match the empty string (infinite loop)", .{r.name}) };
                return error.GrammarError;
            };
        },
        else => {},
    };
    // Left recursion: look for a cycle in the left-position call graph
    const edges = try a.alloc([]const ir.RuleId, g.rules.len);
    for (g.rules, edges) |r, *ed| {
        var out: std.ArrayList(ir.RuleId) = .empty;
        try c.leftRefs(a, r.body, &out);
        ed.* = out.items;
    }
    const color = try a.alloc(u8, g.rules.len); // 0 white, 1 gray, 2 black
    @memset(color, 0);
    var path: std.ArrayList(ir.RuleId) = .empty;
    for (0..g.rules.len) |i| if (color[i] == 0) {
        if (try dfsCycle(a, g, edges, color, &path, @intCast(i))) |cycle| {
            var msg: std.ArrayList(u8) = .empty;
            try msg.appendSlice(a, "left recursion: ");
            for (cycle, 0..) |r, k| {
                if (k > 0) try msg.appendSlice(a, " -> ");
                try msg.appendSlice(a, g.rules[r].name);
            }
            try msg.appendSlice(a, " (use a `pratt` table for operators instead)");
            diag.* = .{ .line = g.rules[cycle[0]].line, .msg = msg.items };
            return error.GrammarError;
        }
    };
}

fn dfsCycle(a: std.mem.Allocator, g: *const ir.Grammar, edges: []const []const ir.RuleId, color: []u8, path: *std.ArrayList(ir.RuleId), r: ir.RuleId) !?[]const ir.RuleId {
    color[r] = 1;
    try path.append(a, r);
    for (edges[r]) |t| {
        if (color[t] == 1) {
            // Cycle found: the slice of path that starts at t
            const idx = std.mem.indexOfScalar(ir.RuleId, path.items, t).?;
            var cyc = try a.dupe(ir.RuleId, path.items[idx..]);
            cyc = try a.realloc(cyc, cyc.len + 1);
            cyc[cyc.len - 1] = t;
            return cyc;
        }
        if (color[t] == 0) if (try dfsCycle(a, g, edges, color, path, t)) |c| return c;
    }
    _ = path.pop();
    color[r] = 2;
    return null;
}

fn exprContains(g: *const ir.Grammar, root: ir.ExprId, target: ir.ExprId) bool {
    if (root == target) return true;
    return switch (g.exprs[root]) {
        .seq, .choice => |rg| blk: {
            for (g.list(rg)) |x| if (exprContains(g, x, target)) break :blk true;
            break :blk false;
        },
        .star, .plus, .opt, .and_pred, .not_pred => |x| exprContains(g, x, target),
        .expect => |x| exprContains(g, x.inner, target),
        .field => |x| exprContains(g, x.inner, target),
        .node => |x| exprContains(g, x.inner, target),
        else => false,
    };
}

// ═══════════════════════════ Tests ═══════════════════════════

test "gramc: minimal grammar compiles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Diag = .{};
    const g = try compile(arena.allocator(),
        \\grammar t;
        \\lexer { skip WS = [ ]+ ; token Ident = [a-z]+ ; punct [ ";" ] }
        \\parser { start <- item* EOF ; item <- Ident ';' ; }
    , &d);
    try std.testing.expectEqual(@as(usize, 2), g.rules.len);
    try std.testing.expect(g.tokenKind("';'") != null);
}

test "gramc: left recursion is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Diag = .{};
    const r = compile(arena.allocator(),
        \\grammar t;
        \\lexer { token Num = [0-9]+ ; punct [ "-" ] }
        \\parser { expr <- expr '-' Num / Num ; }
    , &d);
    try std.testing.expectError(error.GrammarError, r);
    try std.testing.expect(std.mem.indexOf(u8, d.msg, "left recursion: expr -> expr") != null);
}
