//! engine.zig — Grammar IR interpreter: PEG + Pratt.
//!
//! Every ir.Expr evaluation rule lives in one switch inside `eval`, so it stays easy to check against the design doc:
//!
//!   three results   ok / fail / fail_cut ("failed after a cut", so the innermost `/` does not try later branches)
//!   hard error      expect(e, msg) throws error.SyntaxError on failure; only an @recover rule can catch it
//!   diagnostics     record the farthest failure and what was expected there; @label turns a run of tokens into plain language
//!   memoization     an @memo rule caches its result and the events it produced, keyed by (rule, position)
//!   error recovery  an @recover rule, on "failed after making progress" or a hard error: record a diagnostic, skip to a sync token, and emit an Error node
//!
//! The output is an event log (see cst.zig); backtracking truncates the log.
//!
//! Two backends, one evaluation implementation:
//!   * Interpreter  `parseTokens(a, &g, ...)`: g is a runtime Grammar (just compiled by gramc).
//!                  Each step dispatches with `switch (g.exprs[e])`. Editing a .gram does not require a rebuild.
//!   * Generator    `Generated(&G).parseTokens(a, ...)`: G is a comptime-known Grammar
//!                  (the data file build.zig produces with gramc --emit-zig). Every expression and every rule
//!                  is instantiated as its own function; switches, loops, field ids, and token ids are all fixed at compile time.
//!   Both share `ParserT(G)` below: G == null is the interpreter, otherwise the generator. The evaluation logic is written once
//!   (the inline functions evalBody / ruleBody / prattBody), so the two produce identical events, CSTs, and diagnostics, byte for byte.
//!   The differential tests check that across the whole corpus.

const std = @import("std");
const ir = @import("ir.zig");
const lexer = @import("lexer.zig");
const cst_mod = @import("cst.zig");
const hooks_mod = @import("hooks.zig");
const Event = cst_mod.Event;

pub const Diagnostic = struct {
    /// Byte offset (start of the offending token).
    offset: u32,
    message: []const u8,
};

pub const ParseResult = struct {
    lex: lexer.LexResult,
    /// null when parsing fails and cannot recover
    cst: ?cst_mod.Cst,
    diagnostics: []const Diagnostic,
    stats: Stats,
};

pub const Stats = struct { memo_hits: u32 = 0, memo_entries: u32 = 0, events: u32 = 0 };

pub const Options = struct {
    hooks: hooks_mod.Hooks = .none,
};

/// Lex, parse, and build the tree in one step.
pub fn parse(a: std.mem.Allocator, g: *const ir.Grammar, src: []const u8, opts: Options) !ParseResult {
    const lx = try lexer.lex(a, g, src);
    return parseTokens(a, g, src, lx, opts);
}

pub fn parseTokens(a: std.mem.Allocator, g: *const ir.Grammar, src: []const u8, lx: lexer.LexResult, opts: Options) !ParseResult {
    return drive(ParserT(null), a, g, src, lx, opts);
}

/// Comptime-generated parser: G must be a comptime-known Grammar (see the gramc --emit-zig step in build.zig).
pub fn Generated(comptime G: *const ir.Grammar) type {
    return struct {
        const Self = @This();
        pub const grammar = G;
        pub fn parse(a: std.mem.Allocator, src: []const u8, opts: Options) !ParseResult {
            const lx = try lexer.lex(a, G, src);
            return Self.parseTokens(a, src, lx, opts);
        }
        pub fn parseTokens(a: std.mem.Allocator, src: []const u8, lx: lexer.LexResult, opts: Options) !ParseResult {
            return drive(ParserT(G), a, G, src, lx, opts);
        }
    };
}

fn drive(comptime P: type, a: std.mem.Allocator, g: *const ir.Grammar, src: []const u8, lx: lexer.LexResult, opts: Options) !ParseResult {
    var p: P = .{ .a = a, .g = g, .src = src, .toks = lx.tokens, .hooks = opts.hooks };
    // Report lexer errors first.
    for (lx.tokens) |t| if (t.kind == ir.tok_lex_error)
        try p.diags.append(a, .{ .offset = t.start, .message = try std.fmt.allocPrint(a, "invalid character '{s}'", .{src[t.start..t.end]}) });

    var ok = false;
    const start_result = if (P.G) |cg| p.rule(cg.start) else p.rule(g.start);
    if (start_result) |r| {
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

/// Parser state and evaluation logic. G == null: interpreter; G != null: comptime-generated parser.
fn ParserT(comptime G_: ?*const ir.Grammar) type {
    return struct {
        const Parser = @This();
        pub const G = G_;
        const gen = G_ != null;

        a: std.mem.Allocator,
        g: *const ir.Grammar,
        src: []const u8,
        toks: []const lexer.Token,
        hooks: hooks_mod.Hooks,

        pos: u32 = 0,
        events: std.ArrayList(Event) = .empty,

        memo: std.AutoHashMapUnmanaged(u64, MemoEntry) = .empty,
        memo_events: std.ArrayList(Event) = .empty,

        /// Farthest failure position, plus what was expected there.
        far: u32 = 0,
        expected: std.ArrayList(Expected) = .empty,
        /// >0 while inside &e / !e: do not record expectations, and expect does not throw a hard error
        pred_depth: u32 = 0,

        diags: std.ArrayList(Diagnostic) = .empty,
        /// Hard error currently propagating upward.
        pending: ?Diagnostic = null,
        stats: Stats = .{},

        /// The grammar: a comptime constant in generated mode (so g.exprs[e] and the rest are evaluated at compile time).
        inline fn gram(p: *const Parser) *const ir.Grammar {
            if (G) |cg| return cg;
            return p.g;
        }

        // ───────── Dispatch: interpreter = runtime functions; generator = one comptime instance per id ─────────
        //
        // These three inline functions (evalE / rule / pratt) are the only difference between the two backends. In generated mode the id
        // the caller passes is always comptime-known (it comes from the comptime grammar data). The inline functions pass that
        // known-ness along, so evalCt(p, e) can be instantiated per e.

        inline fn evalE(p: *Parser, e: ir.ExprId) PErr!R {
            if (gen) return p.evalCt(e);
            return p.evalRt(e);
        }
        inline fn rule(p: *Parser, rid: ir.RuleId) PErr!R {
            if (gen) return p.ruleCt(rid);
            return p.ruleRt(rid);
        }
        inline fn pratt(p: *Parser, pid: ir.PrattId, min_bp: u32) PErr!R {
            if (gen) return p.prattCt(pid, min_bp);
            return p.prattRt(pid, min_bp);
        }

        fn evalRt(p: *Parser, e: ir.ExprId) PErr!R {
            return p.evalBody(e);
        }
        fn evalCt(p: *Parser, comptime e: ir.ExprId) PErr!R {
            return p.evalBody(e);
        }
        fn ruleRt(p: *Parser, rid: ir.RuleId) PErr!R {
            return p.ruleBody(rid);
        }
        fn ruleCt(p: *Parser, comptime rid: ir.RuleId) PErr!R {
            return p.ruleBody(rid);
        }
        fn prattRt(p: *Parser, pid: ir.PrattId, min_bp: u32) PErr!R {
            return p.prattBody(pid, min_bp);
        }
        fn prattCt(p: *Parser, comptime pid: ir.PrattId, min_bp: u32) PErr!R {
            return p.prattBody(pid, min_bp);
        }

        // ───────── Helpers ─────────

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
        /// Stamp a field name onto top-level (depth 0) events in [start, end) that do not already have one.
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
        /// Wrap the events in [start, end) in a new node (Pratt: the left operand is parsed before we know what to wrap it in).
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
        /// "A, B or C" (deduped, labels first, at most 8 items)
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

        // ───────── Rules ─────────

        inline fn ruleBody(p: *Parser, rid: ir.RuleId) PErr!R {
            const g = p.gram();
            const r = &g.rules[rid];
            const sp = p.pos;
            const use_memo = switch (g.memo_mode) {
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
            const res = p.evalE(r.body) catch |err| {
                if (err == error.SyntaxError and r.recover.len > 0 and p.pred_depth == 0) return p.recover(r, sp, se);
                return err;
            };
            if (res == .ok) {
                if (r.node_kind != null) try p.events.append(p.a, .{ .tag = .close });
            } else {
                p.restore(sp, se);
                // @label: the rule failed at its start → replace the expectations recorded inside it with the rule's name
                if (r.label) |lbl| if (p.pred_depth == 0 and p.far == sp) {
                    if (far_before == sp) p.expected.shrinkRetainingCapacity(exp_before) else p.expected.clearRetainingCapacity();
                    try p.expected.append(p.a, .{ .label = lbl });
                };
                // @recover: failed only after making progress → a real syntax error, rather than "this was never that construct"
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

        /// Error recovery: record one diagnostic; from the rule start, skip tokens until a sync token; wrap the skipped span in an Error node.
        ///   - the first token in the recover list is a terminator and is consumed into the Error node (for example ';');
        ///   - the rest only mean "stop in front of it" (for example 'endmodule');
        ///   - a sync token inside brackets (options.brackets) does not count; an unmatched closing bracket also stops;
        ///   - if the first skipped token is an opening bracket, stop after its matching close (a whole begin…end is one unit).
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
                        // A "stop in front of it" token in the first position cannot stop us (otherwise nothing would be skipped).
                        if (consumed > 0) break;
                    }
                }
                // The same token can close several bracket pairs (')' closes both '(' and "'("); count it once.
                var is_open = false;
                var is_close = false;
                for (p.g.brackets) |br| {
                    if (k == br[0]) is_open = true;
                    if (k == br[1]) is_close = true;
                }
                if (is_close) depth -= 1;
                if (depth < 0) break; // Unmatched closing bracket: it belongs to an outer construct.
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
            // Clear the farthest-failure info so later errors are reported on their own.
            p.far = p.pos;
            p.expected.clearRetainingCapacity();
            if (consumed == 0) {
                p.restore(sp, se);
                return .fail;
            }
            return .ok;
        }

        // ───────── Expression evaluation ─────────

        /// One step of a seq: null = continue; otherwise = the result of the whole seq (already backtracked).
        inline fn seqStep(p: *Parser, x: ir.ExprId, cut: *bool, sp: u32, se: usize) PErr!?R {
            if (p.gram().exprs[x] == .cut) {
                cut.* = true;
                return null;
            }
            const r = try p.evalE(x);
            if (r != .ok) {
                p.restore(sp, se);
                return if (cut.* or r == .fail_cut) .fail_cut else .fail;
            }
            return null;
        }

        /// One branch of a choice: null = try the next; otherwise = the result of the whole choice.
        inline fn choiceStep(p: *Parser, x: ir.ExprId) PErr!?R {
            return switch (try p.evalE(x)) {
                .ok => .ok,
                .fail_cut => .fail, // Committed to this branch: do not try later ones.
                .fail => null,
            };
        }

        inline fn evalBody(p: *Parser, e: ir.ExprId) PErr!R {
            const g = p.gram();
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
                .rule => |r| return p.rule(r),
                .seq => |rg| {
                    const sp = p.pos;
                    const se = p.events.items.len;
                    var cut = false;
                    if (gen) {
                        inline for (comptime g.list(rg)) |x| if (try p.seqStep(x, &cut, sp, se)) |r| return r;
                    } else {
                        for (g.list(rg)) |x| if (try p.seqStep(x, &cut, sp, se)) |r| return r;
                    }
                    return .ok;
                },
                .choice => |rg| {
                    if (gen) {
                        inline for (comptime g.list(rg)) |x| if (try p.choiceStep(x)) |r| return r;
                    } else {
                        for (g.list(rg)) |x| if (try p.choiceStep(x)) |r| return r;
                    }
                    return .fail;
                },
                .star => |x| {
                    while (true) {
                        const before = p.pos;
                        const r = try p.evalE(x);
                        if (r == .fail_cut) return .fail_cut; // Failure after a cut: the whole repetition fails, instead of ending quietly.
                        if (r == .fail or p.pos == before) break;
                    }
                    return .ok;
                },
                .plus => |x| {
                    const r = try p.evalE(x);
                    if (r != .ok) return r;
                    while (true) {
                        const before = p.pos;
                        const r2 = try p.evalE(x);
                        if (r2 == .fail_cut) return .fail_cut;
                        if (r2 == .fail or p.pos == before) break;
                    }
                    return .ok;
                },
                .opt => |x| {
                    const r = try p.evalE(x);
                    return if (r == .fail_cut) .fail_cut else .ok;
                },
                .and_pred, .not_pred => |x| {
                    const sp = p.pos;
                    const se = p.events.items.len;
                    p.pred_depth += 1;
                    const r = p.evalE(x) catch |err| {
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
                    const r = try p.evalE(x.inner);
                    if (r == .ok) return .ok;
                    if (p.pred_depth > 0) return .fail;
                    try p.expectFailed(x.message);
                    return error.SyntaxError;
                },
                .hook => |h| {
                    const view: hooks_mod.TokenView = .{ .g = g, .src = p.src, .tokens = p.toks, .pos = p.pos };
                    const yes = p.hooks.call(p.hooks.ctx, g.hook_names[h.hook], view, h.peek);
                    return if (yes != h.negate) .ok else .fail;
                },
                .field => |f| {
                    const se = p.events.items.len;
                    const r = try p.evalE(f.inner);
                    if (r == .ok) p.setField(se, p.events.items.len, f.id);
                    return r;
                },
                .node => |n| {
                    const se = p.events.items.len;
                    try p.events.append(p.a, .{ .tag = .open, .value = n.kind });
                    const r = try p.evalE(n.inner);
                    if (r == .ok) try p.events.append(p.a, .{ .tag = .close }) else p.events.shrinkRetainingCapacity(se);
                    return r;
                },
                .pratt => |pid| return p.pratt(pid, 0),
            }
        }

        /// expect(e, msg) failed: build the hard-error diagnostic (stored in pending, taken by an @recover rule or the top level).
        fn expectFailed(p: *Parser, message: []const u8) PErr!void {
            // If something already failed farther ahead, that information is more accurate (for example `a + ;` is missing an expression, not ';').
            if (p.far > p.pos) {
                p.pending = try p.farthestDiag();
                return;
            }
            if (p.far < p.pos) {
                p.far = p.pos;
                p.expected.clearRetainingCapacity();
            }
            const t = p.cur();
            const found = try p.tokenDesc(t);
            const list = if (p.expected.items.len > 0) try p.expectedList() else "";
            // Drop the second half of a repetition such as "expected module item: expected module item, found …".
            const redundant = std.mem.eql(u8, list, message) or
                (std.mem.startsWith(u8, message, "expected ") and std.mem.eql(u8, list, message["expected ".len..]));
            const msg = if (p.expected.items.len > 0 and !redundant)
                try std.fmt.allocPrint(p.a, "{s}: expected {s}, found {s}", .{ message, list, found })
            else
                try std.fmt.allocPrint(p.a, "{s}, found {s}", .{ message, found });
            p.pending = .{ .offset = t.start, .message = msg };
        }

        // ───────── Pratt ─────────
        //
        //   parse(min_bp):
        //     lhs = prefix operator ? Prefix(op, parse(prefix_bp)) : atom
        //     loop: find an infix/postfix operator with left_bp >= min_bp; stop if none
        //           infix: lhs = Infix(lhs, op, parse(right_bp)); postfix: lhs = Postfix(lhs, op)
        //
        // An operator's pattern is an arbitrary PEG expression (for example `'?' mid:expr ':'`), so ternary, inside {…}, and […] are ordinary entries.

        const PrefixStep = enum { next, applied, failed };

        /// Try one prefix entry.
        inline fn prefixStep(p: *Parser, pid: ir.PrattId, en: ir.OpEntry, sp: u32, se: usize) PErr!PrefixStep {
            if (en.form != .prefix) return .next;
            const g = p.gram();
            const r = try p.evalE(en.pattern);
            if (r != .ok) {
                p.restore(sp, se);
                return .next;
            }
            p.setField(se, p.events.items.len, g.f_op);
            const os = p.events.items.len;
            if (try p.pratt(pid, ir.prefixBp(en.level)) != .ok) {
                p.restore(sp, se);
                return .failed;
            }
            p.setField(os, p.events.items.len, g.f_operand);
            try p.wrap(se, en.node_kind);
            return .applied;
        }

        const LoopStep = enum { next, applied, stop };

        /// Try one infix/postfix entry.
        inline fn loopStep(p: *Parser, pid: ir.PrattId, en: ir.OpEntry, min_bp: u32, se: usize) PErr!LoopStep {
            if (en.form == .prefix) return .next;
            const g = p.gram();
            const bp = ir.infixBp(en.level, en.assoc);
            const lbp = if (en.form == .infix) bp.left else ir.postfixBp(en.level);
            if (lbp < min_bp) return .next;

            const opp = p.pos;
            const ops = p.events.items.len;
            if (try p.evalE(en.pattern) != .ok) {
                p.restore(opp, ops);
                return .next;
            }
            p.setField(ops, p.events.items.len, g.f_op);
            if (en.form == .infix) {
                const rs = p.events.items.len;
                if (try p.pratt(pid, bp.right) != .ok) {
                    // Missing right operand: undo this operator and end the expression here (the outer layer reports the error).
                    p.restore(opp, ops);
                    return .stop;
                }
                p.setField(rs, p.events.items.len, g.f_rhs);
                p.setField(se, ops, g.f_lhs);
            } else {
                p.setField(se, ops, g.f_operand);
            }
            try p.wrap(se, en.node_kind);
            return .applied;
        }

        inline fn prattBody(p: *Parser, pid: ir.PrattId, min_bp: u32) PErr!R {
            const g = p.gram();
            const pt = &g.pratts[pid];
            const sp = p.pos;
            const se = p.events.items.len;

            // 1. Prefix operator or atom
            const far_before = p.far;
            const exp_before = p.expected.items.len;
            var have_lhs = false;
            if (gen) {
                inline for (comptime pt.entries) |en| switch (try p.prefixStep(pid, en, sp, se)) {
                    .next => {},
                    .applied => {
                        have_lhs = true;
                        break;
                    },
                    .failed => return .fail,
                };
            } else {
                for (pt.entries) |en| switch (try p.prefixStep(pid, en, sp, se)) {
                    .next => {},
                    .applied => {
                        have_lhs = true;
                        break;
                    },
                    .failed => return .fail,
                };
            }
            if (!have_lhs) {
                if (try p.evalE(pt.operand) != .ok) {
                    p.restore(sp, se);
                    // Same as a rule's @label: failed at the start → report "expected expression", not a long list of prefix operators.
                    if (pt.label) |lbl| if (p.pred_depth == 0 and p.far == sp) {
                        if (far_before == sp) p.expected.shrinkRetainingCapacity(exp_before) else p.expected.clearRetainingCapacity();
                        try p.expected.append(p.a, .{ .label = lbl });
                    };
                    return .fail;
                }
            }

            // 2. Infix/postfix loop: each round scans from the start for the first operator that applies.
            outer: while (true) {
                if (gen) {
                    inline for (comptime pt.entries) |en| switch (try p.loopStep(pid, en, min_bp, se)) {
                        .next => {},
                        .applied => continue :outer,
                        .stop => break :outer,
                    };
                } else {
                    for (pt.entries) |en| switch (try p.loopStep(pid, en, min_bp, se)) {
                        .next => {},
                        .applied => continue :outer,
                        .stop => break :outer,
                    };
                }
                break;
            }
            return .ok;
        }
    };
}
