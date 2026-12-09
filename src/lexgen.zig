//! lexgen.zig — 把文法词法段的正则编译成 DFA。
//!
//! 流程（教科书做法）：
//!   正则 AST ──Thompson 构造──▶ NFA ──子集构造──▶ DFA（每个状态 256 路转移表）
//! 多条词法规则合并成一个 NFA，每条规则的终态带"优先级"（声明顺序）；
//! 运行时做最长匹配，同样长时优先级小（先声明）的赢。
//!
//! 词法正则只允许正则子集：字面量、字符类、`.`、序列、`|`、`* + ?`、fragment 引用。
//! 没有前瞻/回溯，所以一定能变成 DFA。

const std = @import("std");
const ir = @import("ir.zig");

pub const CharSet = std.StaticBitSet(256);

pub const Re = union(enum) {
    lit: []const u8,
    class: *const CharSet,
    any,
    seq: []const Re,
    alt: []const Re,
    star: *const Re,
    plus: *const Re,
    opt: *const Re,
    /// fragment 引用（按名字，构建时展开）
    ref: []const u8,
};

pub const LexRuleSpec = struct {
    name: []const u8,
    kind: ir.TokenKind,
    re: Re,
};

pub const BuildError = error{ OutOfMemory, UndefinedFragment, FragmentTooDeep, EmptyToken };

const Edge = struct { set: CharSet, to: u32 };
const NState = struct {
    eps: std.ArrayList(u32) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    /// 接受的规则优先级（下标），null = 非终态
    accept: ?u32 = null,
};
const Frag = struct { start: u32, end: u32 };

const Nfa = struct {
    a: std.mem.Allocator,
    states: std.ArrayList(NState) = .empty,
    fragments: *const std.StringHashMapUnmanaged(Re),
    /// 出错时记录是哪个名字
    bad_name: []const u8 = "",

    fn new(n: *Nfa) !u32 {
        try n.states.append(n.a, .{});
        return @intCast(n.states.items.len - 1);
    }
    fn eps(n: *Nfa, from: u32, to: u32) !void {
        try n.states.items[from].eps.append(n.a, to);
    }
    fn edge(n: *Nfa, from: u32, set: CharSet, to: u32) !void {
        try n.states.items[from].edges.append(n.a, .{ .set = set, .to = to });
    }

    fn build(n: *Nfa, re: Re, depth: u32) BuildError!Frag {
        if (depth > 64) return error.FragmentTooDeep;
        switch (re) {
            .lit => |s| {
                const start = try n.new();
                var cur = start;
                for (s) |c| {
                    const nx = try n.new();
                    var set = CharSet.empty;
                    set.set(c);
                    try n.edge(cur, set, nx);
                    cur = nx;
                }
                return .{ .start = start, .end = cur };
            },
            .class => |set| {
                const s = try n.new();
                const e = try n.new();
                try n.edge(s, set.*, e);
                return .{ .start = s, .end = e };
            },
            .any => {
                const s = try n.new();
                const e = try n.new();
                try n.edge(s, CharSet.full, e);
                return .{ .start = s, .end = e };
            },
            .seq => |items| {
                const start = try n.new();
                var cur = start;
                for (items) |it| {
                    const f = try n.build(it, depth);
                    try n.eps(cur, f.start);
                    cur = f.end;
                }
                return .{ .start = start, .end = cur };
            },
            .alt => |items| {
                const s = try n.new();
                const e = try n.new();
                for (items) |it| {
                    const f = try n.build(it, depth);
                    try n.eps(s, f.start);
                    try n.eps(f.end, e);
                }
                return .{ .start = s, .end = e };
            },
            .star => |inner| {
                const s = try n.new();
                const e = try n.new();
                const f = try n.build(inner.*, depth);
                try n.eps(s, f.start);
                try n.eps(s, e);
                try n.eps(f.end, f.start);
                try n.eps(f.end, e);
                return .{ .start = s, .end = e };
            },
            .plus => |inner| {
                const e = try n.new();
                const f = try n.build(inner.*, depth);
                try n.eps(f.end, f.start);
                try n.eps(f.end, e);
                return .{ .start = f.start, .end = e };
            },
            .opt => |inner| {
                const s = try n.new();
                const e = try n.new();
                const f = try n.build(inner.*, depth);
                try n.eps(s, f.start);
                try n.eps(s, e);
                try n.eps(f.end, e);
                return .{ .start = s, .end = e };
            },
            .ref => |name| {
                const r = n.fragments.get(name) orelse {
                    n.bad_name = name;
                    return error.UndefinedFragment;
                };
                return n.build(r, depth + 1);
            },
        }
    }

    /// ε-闭包，结果排好序（作为 DFA 状态的键）。
    fn closure(n: *Nfa, seed: []const u32, out: *std.ArrayList(u32), seen: []bool) !void {
        out.clearRetainingCapacity();
        @memset(seen, false);
        var stack: std.ArrayList(u32) = .empty;
        defer stack.deinit(n.a);
        for (seed) |s| if (!seen[s]) {
            seen[s] = true;
            try stack.append(n.a, s);
        };
        while (stack.pop()) |s| {
            try out.append(n.a, s);
            for (n.states.items[s].eps.items) |t| if (!seen[t]) {
                seen[t] = true;
                try stack.append(n.a, t);
            };
        }
        std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    }
};

pub const Dfa = struct { trans: []u32, accept: []ir.TokenKind, n_states: u32 };

/// rules 的顺序就是优先级。fragments：名字 → 正则。
pub fn buildDfa(
    a: std.mem.Allocator,
    rules: []const LexRuleSpec,
    fragments: *const std.StringHashMapUnmanaged(Re),
    bad_name: *[]const u8,
) BuildError!Dfa {
    var nfa: Nfa = .{ .a = a, .fragments = fragments };
    const root = try nfa.new();
    for (rules, 0..) |r, prio| {
        const f = nfa.build(r.re, 0) catch |e| {
            bad_name.* = if (e == error.UndefinedFragment) nfa.bad_name else r.name;
            return e;
        };
        try nfa.eps(root, f.start);
        nfa.states.items[f.end].accept = @intCast(prio);
    }

    const n_nfa = nfa.states.items.len;
    const seen = try a.alloc(bool, n_nfa);

    var keys: std.StringHashMapUnmanaged(u32) = .empty;
    var sets: std.ArrayList([]const u32) = .empty;
    var trans: std.ArrayList(u32) = .empty;
    var accept: std.ArrayList(ir.TokenKind) = .empty;

    var tmp: std.ArrayList(u32) = .empty;
    var move: std.ArrayList(u32) = .empty;

    // 状态 0 = 起始状态
    try nfa.closure(&.{root}, &tmp, seen);
    {
        const owned = try a.dupe(u32, tmp.items);
        try keys.put(a, std.mem.sliceAsBytes(owned), 0);
        try sets.append(a, owned);
    }

    var i: usize = 0;
    while (i < sets.items.len) : (i += 1) {
        const cur = sets.items[i];
        // 接受：优先级最小的那个规则
        var best: ?u32 = null;
        for (cur) |s| if (nfa.states.items[s].accept) |p| {
            if (best == null or p < best.?) best = p;
        };
        try accept.append(a, if (best) |p| rules[p].kind else ir.LexTables.no_accept);

        const row_base = trans.items.len;
        try trans.appendNTimes(a, ir.LexTables.dead, 256);
        for (0..256) |b| {
            move.clearRetainingCapacity();
            for (cur) |s| for (nfa.states.items[s].edges.items) |e| {
                if (e.set.isSet(b)) try move.append(a, e.to);
            };
            if (move.items.len == 0) continue;
            try nfa.closure(move.items, &tmp, seen);
            const key = std.mem.sliceAsBytes(tmp.items);
            const target = if (keys.get(key)) |t| t else blk: {
                const owned = try a.dupe(u32, tmp.items);
                const id: u32 = @intCast(sets.items.len);
                try keys.put(a, std.mem.sliceAsBytes(owned), id);
                try sets.append(a, owned);
                break :blk id;
            };
            trans.items[row_base + b] = target;
        }
    }
    // 起始状态不能是接受态（否则会匹配空串，词法器死循环）
    if (accept.items[0] != ir.LexTables.no_accept) return error.EmptyToken;
    return .{ .trans = trans.items, .accept = accept.items, .n_states = @intCast(sets.items.len) };
}

test "dfa longest match and priority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var digits = CharSet.empty;
    for ('0'..'9' + 1) |c| digits.set(c);
    const d_plus = Re{ .plus = &Re{ .class = &digits } };
    const rules = [_]LexRuleSpec{
        .{ .name = "LT", .kind = 2, .re = .{ .lit = "<" } },
        .{ .name = "LE", .kind = 3, .re = .{ .lit = "<=" } },
        .{ .name = "Num", .kind = 4, .re = d_plus },
    };
    const frags: std.StringHashMapUnmanaged(Re) = .empty;
    var bad: []const u8 = "";
    const dfa = try buildDfa(a, &rules, &frags, &bad);
    // 走 "<=" ：第一步接受 LT，第二步接受 LE
    const s1 = dfa.trans['<'];
    try std.testing.expectEqual(@as(ir.TokenKind, 2), dfa.accept[s1]);
    const s2 = dfa.trans[s1 * 256 + '='];
    try std.testing.expectEqual(@as(ir.TokenKind, 3), dfa.accept[s2]);
}
