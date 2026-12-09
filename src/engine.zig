//! engine.zig — Grammar IR 解释器：PEG + Pratt。
//!
//! 每种 ir.Expr 的求值规则都集中在 `eval` 的一个 switch 里，便于对照设计文档：
//!
//!   结果三态   ok / fail / fail_cut（"在 cut 之后失败"，会让最内层的 `/` 不再试后面的分支）
//!   硬错误     expect(e, msg) 失败时抛出 error.SyntaxError，只有 @recover 规则能接住
//!   报错       记录"最远失败位置"和那里期望过的东西；@label 把一串 token 换成人话
//!   记忆化     @memo 规则按 (规则, 位置) 缓存结果和它产生的事件
//!   错误恢复   @recover 规则在"有进展后失败"或硬错误时：记诊断、跳到同步 token、产出 Error 节点
//!
//! 输出是事件日志（见 cst.zig），回溯 = 截断日志。

const std = @import("std");
const ir = @import("ir.zig");
const lexer = @import("lexer.zig");
const cst_mod = @import("cst.zig");
const hooks_mod = @import("hooks.zig");
const Event = cst_mod.Event;

pub const Diagnostic = struct {
    /// 字节偏移（出错 token 的起点）
    offset: u32,
    message: []const u8,
};

pub const ParseResult = struct {
    lex: lexer.LexResult,
    /// 解析失败且无法恢复时为 null
    cst: ?cst_mod.Cst,
    diagnostics: []const Diagnostic,
    stats: Stats,
};

pub const Stats = struct { memo_hits: u32 = 0, memo_entries: u32 = 0, events: u32 = 0 };

pub const Options = struct {
    hooks: hooks_mod.Hooks = .none,
};

/// 词法 + 解析 + 建树，一步完成。
pub fn parse(a: std.mem.Allocator, g: *const ir.Grammar, src: []const u8, opts: Options) !ParseResult {
    const lx = try lexer.lex(a, g, src);
    return parseTokens(a, g, src, lx, opts);
}

pub fn parseTokens(a: std.mem.Allocator, g: *const ir.Grammar, src: []const u8, lx: lexer.LexResult, opts: Options) !ParseResult {
    var p: Parser = .{ .a = a, .g = g, .src = src, .toks = lx.tokens, .hooks = opts.hooks };
    // 词法错误先报出来
    for (lx.tokens) |t| if (t.kind == ir.tok_lex_error)
        try p.diags.append(a, .{ .offset = t.start, .message = try std.fmt.allocPrint(a, "invalid character '{s}'", .{src[t.start..t.end]}) });

    var ok = false;
    if (p.evalRule(g.start)) |r| {
        ok = r == .ok;
        if (!ok) try p.diags.append(a, try p.farthestDiag());
    } else |err| switch (err) {
        error.SyntaxError => try p.diags.append(a, p.pending orelse try p.farthestDiag()),
        error.OutOfMemory => return error.OutOfMemory,
    }
    const tree = if (ok) try cst_mod.build(a, g, src, lx, p.events.items) else null;
    p.stats.events = @intCast(p.events.items.len);
    p.stats.memo_entries = p.memo.count();
    return .{ .lex = lx, .cst = tree, .diagnostics = p.diags.items, .stats = p.stats };
}

const R = enum { ok, fail, fail_cut };
const PErr = error{ SyntaxError, OutOfMemory };

const Expected = union(enum) { token: ir.TokenKind, label: []const u8 };

const MemoEntry = struct { ok: bool, end: u32, ev_start: u32, ev_len: u32 };

const Parser = struct {
    a: std.mem.Allocator,
    g: *const ir.Grammar,
    src: []const u8,
    toks: []const lexer.Token,
    hooks: hooks_mod.Hooks,

    pos: u32 = 0,
    events: std.ArrayList(Event) = .empty,

    memo: std.AutoHashMapUnmanaged(u64, MemoEntry) = .empty,
    memo_events: std.ArrayList(Event) = .empty,

    /// 最远失败位置 + 那里期望过的东西
    far: u32 = 0,
    expected: std.ArrayList(Expected) = .empty,
    /// >0 时处于 &e / !e 内部：不记录期望、expect 不抛硬错误
    pred_depth: u32 = 0,

    diags: std.ArrayList(Diagnostic) = .empty,
    /// 正在向上传播的硬错误
    pending: ?Diagnostic = null,
    stats: Stats = .{},

    // ───────── 小工具 ─────────

    fn cur(p: *const Parser) lexer.Token {
        return p.toks[p.pos];
    }
    fn restore(p: *Parser, pos: u32, ev: usize) void {
        p.pos = pos;
        p.events.shrinkRetainingCapacity(ev);
    }
    fn recordFail(p: *Parser, ex: Expected) !void {
        if (p.pred_depth > 0) return;
        if (p.pos > p.far) {
            p.far = p.pos;
            p.expected.clearRetainingCapacity();
        }
        if (p.pos == p.far) try p.expected.append(p.a, ex);
    }
    /// 给 [start, end) 里"顶层"（深度 0）且尚无字段名的事件打上字段名。
    fn setField(p: *Parser, start: usize, end: usize, f: ir.FieldId) void {
        var depth: u32 = 0;
        for (p.events.items[start..end]) |*ev| switch (ev.tag) {
            .open => {
                if (depth == 0 and ev.field == ir.field_none) ev.field = f;
                depth += 1;
            },
            .close => depth -= 1,
            .token => if (depth == 0 and ev.field == ir.field_none) {
                ev.field = f;
            },
        };
    }
    /// 把 [start, 末尾) 的事件包进一个新节点（Pratt 用：先解析了左操作数，才知道要包起来）。
    fn wrap(p: *Parser, start: usize, kind: ir.NodeKind) !void {
        try p.events.insert(p.a, start, .{ .tag = .open, .value = kind });
        try p.events.append(p.a, .{ .tag = .close });
    }

    fn tokenDesc(p: *Parser, t: lexer.Token) ![]const u8 {
        if (t.kind == ir.tok_eof) return "end of file";
        const name = p.g.token_names[t.kind];
        const text = p.src[t.start..t.end];
        if (name[0] == '\'') return name;
        if (t.kind == ir.tok_lex_error) return std.fmt.allocPrint(p.a, "invalid character '{s}'", .{text});
        return std.fmt.allocPrint(p.a, "{s} '{s}'", .{ name, text });
    }
    /// "A, B or C"（去重，label 排在前面，最多 8 项）
    fn expectedList(p: *Parser) ![]const u8 {
        var seen: std.ArrayList([]const u8) = .empty;
        for ([_]bool{ true, false }) |labels_first| for (p.expected.items) |ex| {
            const s: []const u8 = switch (ex) {
                .label => |l| if (labels_first) l else continue,
                .token => |k| if (!labels_first) p.g.token_names[k] else continue,
            };
            for (seen.items) |x| {
                if (std.mem.eql(u8, x, s)) break;
            } else try seen.append(p.a, s);
        };
        var out: std.ArrayList(u8) = .empty;
        const max = 8;
        for (seen.items[0..@min(seen.items.len, max)], 0..) |s, i| {
            if (i > 0) try out.appendSlice(p.a, if (i + 1 == @min(seen.items.len, max) and seen.items.len <= max) " or " else ", ");
            try out.appendSlice(p.a, s);
        }
        if (seen.items.len > max) try out.appendSlice(p.a, ", …");
        return out.items;
    }
    fn farthestDiag(p: *Parser) !Diagnostic {
        const t = p.toks[@min(p.far, p.toks.len - 1)];
        const found = try p.tokenDesc(t);
        const msg = if (p.expected.items.len == 0)
            try std.fmt.allocPrint(p.a, "unexpected {s}", .{found})
        else
            try std.fmt.allocPrint(p.a, "expected {s}, found {s}", .{ try p.expectedList(), found });
        return .{ .offset = t.start, .message = msg };
    }

    // ───────── 规则 ─────────

    fn evalRule(p: *Parser, rid: ir.RuleId) PErr!R {
        const r = &p.g.rules[rid];
        const sp = p.pos;
        const use_memo = switch (p.g.memo_mode) {
            .none => false,
            .annotated => r.memo,
            .all => true,
        };
        const key = (@as(u64, rid) << 32) | sp;
        if (use_memo) if (p.memo.get(key)) |m| {
            p.stats.memo_hits += 1;
            if (!m.ok) return .fail;
            try p.events.appendSlice(p.a, p.memo_events.items[m.ev_start..][0..m.ev_len]);
            p.pos = m.end;
            return .ok;
        };

        const se = p.events.items.len;
        const far_before = p.far;
        const exp_before = p.expected.items.len;
        const diags_before = p.diags.items.len;

        if (r.node_kind) |k| try p.events.append(p.a, .{ .tag = .open, .value = k, .elide = r.elide });
        const res = p.eval(r.body) catch |err| {
            if (err == error.SyntaxError and r.recover.len > 0 and p.pred_depth == 0) return p.recover(r, sp, se);
            return err;
        };
        if (res == .ok) {
            if (r.node_kind != null) try p.events.append(p.a, .{ .tag = .close });
        } else {
            p.restore(sp, se);
            // @label：规则在起点就失败 → 把它内部记录的期望换成规则的名字
            if (r.label) |lbl| if (p.pred_depth == 0 and p.far == sp) {
                if (far_before == sp) p.expected.shrinkRetainingCapacity(exp_before) else p.expected.clearRetainingCapacity();
                try p.expected.append(p.a, .{ .label = lbl });
            };
            // @recover：有进展之后才失败 → 这是一处真正的语法错误，而不是"这里本来就不是它"
            if (r.recover.len > 0 and p.pred_depth == 0 and p.far > sp and p.far > far_before)
                return p.recover(r, sp, se);
        }
        if (use_memo and p.diags.items.len == diags_before) {
            const ev_start: u32 = @intCast(p.memo_events.items.len);
            try p.memo_events.appendSlice(p.a, p.events.items[se..]);
            try p.memo.put(p.a, key, .{ .ok = res == .ok, .end = p.pos, .ev_start = ev_start, .ev_len = @intCast(p.events.items.len - se) });
        }
        return if (res == .ok) .ok else .fail;
    }

    /// 错误恢复：记一条诊断；从规则起点跳过 token，直到同步 token；跳过的部分包成 Error 节点。
    ///   - recover 列表的第一个 token 是"终结符"，会被吃进 Error 节点（例如 ';'）；
    ///   - 其余 token 只是"停在它前面"（例如 'endmodule'）；
    ///   - 括号（options.brackets）内部的同步 token 不算；遇到不配对的右括号也停；
    ///   - 如果第一个被跳过的 token 就是左括号，则在与它配对的右括号之后停（整块 begin…end 视为一个单位）。
    fn recover(p: *Parser, r: *const ir.Rule, sp: u32, se: usize) PErr!R {
        const d = p.pending orelse try p.farthestDiag();
        p.pending = null;
        try p.diags.append(p.a, d);
        p.restore(sp, se);

        try p.events.append(p.a, .{ .tag = .open, .value = ir.node_error });
        var depth: i32 = 0;
        var consumed: u32 = 0;
        var first_opened = false;
        while (p.cur().kind != ir.tok_eof) {
            const k = p.cur().kind;
            if (depth == 0) {
                if (std.mem.indexOfScalar(ir.TokenKind, r.recover, k)) |i| {
                    if (r.recover_consume[i]) {
                        try p.events.append(p.a, .{ .tag = .token, .value = p.pos });
                        p.pos += 1;
                        consumed += 1;
                        break;
                    }
                    // "停在它前面"的 token 出现在第一个位置时不能停（否则什么都没跳过）
                    if (consumed > 0) break;
                }
            }
            // 同一个 token 可能是多对括号的关闭符（')' 同时关闭 '(' 和 "'("），只算一次
            var is_open = false;
            var is_close = false;
            for (p.g.brackets) |br| {
                if (k == br[0]) is_open = true;
                if (k == br[1]) is_close = true;
            }
            if (is_close) depth -= 1;
            if (depth < 0) break; // 不配对的右括号：属于外层结构
            if (is_open) {
                depth += 1;
                if (consumed == 0) first_opened = true;
            }
            try p.events.append(p.a, .{ .tag = .token, .value = p.pos });
            p.pos += 1;
            consumed += 1;
            if (first_opened and depth == 0) break;
        }
        try p.events.append(p.a, .{ .tag = .close });
        // 清空最远失败信息，让后面的错误独立报告
        p.far = p.pos;
        p.expected.clearRetainingCapacity();
        if (consumed == 0) {
            p.restore(sp, se);
            return .fail;
        }
        return .ok;
    }

    // ───────── 表达式求值 ─────────

    fn eval(p: *Parser, e: ir.ExprId) PErr!R {
        const g = p.g;
        switch (g.exprs[e]) {
            .empty, .cut => return .ok,
            .any_token => {
                if (p.cur().kind == ir.tok_eof) {
                    try p.recordFail(.{ .label = "any token" });
                    return .fail;
                }
                try p.events.append(p.a, .{ .tag = .token, .value = p.pos });
                p.pos += 1;
                return .ok;
            },
            .token => |k| {
                if (p.cur().kind == k) {
                    try p.events.append(p.a, .{ .tag = .token, .value = p.pos });
                    p.pos += 1;
                    return .ok;
                }
                try p.recordFail(.{ .token = k });
                return .fail;
            },
            .rule => |r| return p.evalRule(r),
            .seq => |rg| {
                const sp = p.pos;
                const se = p.events.items.len;
                var cut = false;
                for (g.list(rg)) |x| {
                    if (g.exprs[x] == .cut) {
                        cut = true;
                        continue;
                    }
                    const r = try p.eval(x);
                    if (r != .ok) {
                        p.restore(sp, se);
                        return if (cut or r == .fail_cut) .fail_cut else .fail;
                    }
                }
                return .ok;
            },
            .choice => |rg| {
                for (g.list(rg)) |x| switch (try p.eval(x)) {
                    .ok => return .ok,
                    .fail_cut => return .fail, // 已提交到这个分支：不再试后面的
                    .fail => {},
                };
                return .fail;
            },
            .star => |x| {
                while (true) {
                    const before = p.pos;
                    const r = try p.eval(x);
                    if (r == .fail_cut) return .fail_cut; // cut 之后失败：整个重复失败，而不是悄悄结束
                    if (r == .fail or p.pos == before) break;
                }
                return .ok;
            },
            .plus => |x| {
                const r = try p.eval(x);
                if (r != .ok) return r;
                while (true) {
                    const before = p.pos;
                    const r2 = try p.eval(x);
                    if (r2 == .fail_cut) return .fail_cut;
                    if (r2 == .fail or p.pos == before) break;
                }
                return .ok;
            },
            .opt => |x| {
                const r = try p.eval(x);
                return if (r == .fail_cut) .fail_cut else .ok;
            },
            .and_pred, .not_pred => |x| {
                const sp = p.pos;
                const se = p.events.items.len;
                p.pred_depth += 1;
                const r = p.eval(x) catch |err| {
                    p.pred_depth -= 1;
                    return err;
                };
                p.pred_depth -= 1;
                p.restore(sp, se);
                const matched = r == .ok;
                const want = g.exprs[e] == .and_pred;
                return if (matched == want) .ok else .fail;
            },
            .expect => |x| {
                const r = try p.eval(x.inner);
                if (r == .ok) return .ok;
                if (p.pred_depth > 0) return .fail;
                // 如果更远处已经失败过，那里的信息更准确（例如 `a + ;` 缺的是表达式而不是 ';'）
                if (p.far > p.pos) {
                    p.pending = try p.farthestDiag();
                } else {
                    if (p.far < p.pos) {
                        p.far = p.pos;
                        p.expected.clearRetainingCapacity();
                    }
                    const t = p.cur();
                    const found = try p.tokenDesc(t);
                    const list = if (p.expected.items.len > 0) try p.expectedList() else "";
                    // "expected module item: expected module item, found …" 这种重复就省掉后半
                    const redundant = std.mem.eql(u8, list, x.message) or
                        (std.mem.startsWith(u8, x.message, "expected ") and std.mem.eql(u8, list, x.message["expected ".len..]));
                    const msg = if (p.expected.items.len > 0 and !redundant)
                        try std.fmt.allocPrint(p.a, "{s}: expected {s}, found {s}", .{ x.message, list, found })
                    else
                        try std.fmt.allocPrint(p.a, "{s}, found {s}", .{ x.message, found });
                    p.pending = .{ .offset = t.start, .message = msg };
                }
                return error.SyntaxError;
            },
            .hook => |h| {
                const view: hooks_mod.TokenView = .{ .g = g, .src = p.src, .tokens = p.toks, .pos = p.pos };
                const yes = p.hooks.call(p.hooks.ctx, g.hook_names[h.hook], view, h.peek);
                return if (yes != h.negate) .ok else .fail;
            },
            .field => |f| {
                const se = p.events.items.len;
                const r = try p.eval(f.inner);
                if (r == .ok) p.setField(se, p.events.items.len, f.id);
                return r;
            },
            .node => |n| {
                const se = p.events.items.len;
                try p.events.append(p.a, .{ .tag = .open, .value = n.kind });
                const r = try p.eval(n.inner);
                if (r == .ok) try p.events.append(p.a, .{ .tag = .close }) else p.events.shrinkRetainingCapacity(se);
                return r;
            },
            .pratt => |pid| return p.evalPratt(pid, 0),
        }
    }

    // ───────── Pratt ─────────
    //
    //   parse(min_bp):
    //     lhs = 前缀运算符 ? Prefix(op, parse(prefix_bp)) : 原子
    //     循环：找一个 left_bp >= min_bp 的中缀/后缀运算符；找不到就结束
    //           中缀：lhs = Infix(lhs, op, parse(right_bp))；后缀：lhs = Postfix(lhs, op)
    //
    // 运算符的"模式"是任意 PEG 表达式（例如 `'?' mid:expr ':'`），所以三元、inside {…}、[…] 都是普通条目。
    fn evalPratt(p: *Parser, pid: ir.PrattId, min_bp: u32) PErr!R {
        const g = p.g;
        const pt = g.pratts[pid];
        const sp = p.pos;
        const se = p.events.items.len;

        // 1. 前缀运算符或原子
        const far_before = p.far;
        const exp_before = p.expected.items.len;
        var have_lhs = false;
        for (pt.entries) |en| if (en.form == .prefix) {
            const r = try p.eval(en.pattern);
            if (r != .ok) {
                p.restore(sp, se);
                continue;
            }
            p.setField(se, p.events.items.len, g.f_op);
            const os = p.events.items.len;
            if (try p.evalPratt(pid, ir.prefixBp(en.level)) != .ok) {
                p.restore(sp, se);
                return .fail;
            }
            p.setField(os, p.events.items.len, g.f_operand);
            try p.wrap(se, en.node_kind);
            have_lhs = true;
            break;
        };
        if (!have_lhs) {
            if (try p.eval(pt.operand) != .ok) {
                p.restore(sp, se);
                // 和规则的 @label 一样：在起点就失败 → 报 "expected expression"，而不是一长串前缀运算符
                if (pt.label) |lbl| if (p.pred_depth == 0 and p.far == sp) {
                    if (far_before == sp) p.expected.shrinkRetainingCapacity(exp_before) else p.expected.clearRetainingCapacity();
                    try p.expected.append(p.a, .{ .label = lbl });
                };
                return .fail;
            }
        }

        // 2. 中缀/后缀循环
        outer: while (true) {
            for (pt.entries) |en| {
                if (en.form == .prefix) continue;
                const bp = ir.infixBp(en.level, en.assoc);
                const lbp = if (en.form == .infix) bp.left else ir.postfixBp(en.level);
                if (lbp < min_bp) continue;

                const opp = p.pos;
                const ops = p.events.items.len;
                if (try p.eval(en.pattern) != .ok) {
                    p.restore(opp, ops);
                    continue;
                }
                p.setField(ops, p.events.items.len, g.f_op);
                if (en.form == .infix) {
                    const rs = p.events.items.len;
                    if (try p.evalPratt(pid, bp.right) != .ok) {
                        // 右操作数缺失：撤销这个运算符，表达式到此为止（外层会在这里报错）
                        p.restore(opp, ops);
                        break :outer;
                    }
                    p.setField(rs, p.events.items.len, g.f_rhs);
                    p.setField(se, ops, g.f_lhs);
                } else {
                    p.setField(se, ops, g.f_operand);
                }
                try p.wrap(se, en.node_kind);
                continue :outer;
            }
            break;
        }
        return .ok;
    }
};
