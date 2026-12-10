//! lexgen.zig — Compile the regexes in the grammar's lexer section into a DFA.
//!
//! Pipeline (the textbook approach):
//!   regex AST ──Thompson construction──▶ NFA ──subset construction──▶ DFA (a 256-way transition table per state)
//! Several lexer rules are merged into one NFA; each rule's accepting state carries a "priority" (declaration order).
//! At runtime the longest match wins, and on a tie the smaller priority (the one declared first) wins.
//!
//! Lexer regexes allow only a regular subset: literals, character classes, `.`, sequences, `|`, `* + ?`, and fragment references.
//! There is no lookahead and no backtracking, so they can always become a DFA.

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
    /// Fragment reference (by name; expanded at build time)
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
    /// Priority (index) of the accepted rule; null = not an accepting state
    accept: ?u32 = null,
};
const Frag = struct { start: u32, end: u32 };

const NFA = struct {
    a: std.mem.Allocator,
    states: std.ArrayList(NState) = .empty,
    fragments: *const std.StringHashMapUnmanaged(Re),
    /// On error, which name it was
    bad_name: []const u8 = "",

    fn new(n: *NFA) !u32 {
        try n.states.append(n.a, .{});
        return @intCast(n.states.items.len - 1);
    }
    fn eps(n: *NFA, from: u32, to: u32) !void {
        try n.states.items[from].eps.append(n.a, to);
    }
    fn edge(n: *NFA, from: u32, set: CharSet, to: u32) !void {
        try n.states.items[from].edges.append(n.a, .{ .set = set, .to = to });
    }

    fn build(n: *NFA, re: Re, depth: u32) BuildError!Frag {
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

    /// ε-closure; the result is sorted (it is the key of a DFA state).
    fn closure(n: *NFA, seed: []const u32, out: *std.ArrayList(u32), seen: []bool) !void {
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

pub const DFA = struct { trans: []u32, accept: []ir.TokenKind, n_states: u32 };

/// The order of `rules` is the priority. `fragments`: name → regex.
pub fn buildDFA(
    a: std.mem.Allocator,
    rules: []const LexRuleSpec,
    fragments: *const std.StringHashMapUnmanaged(Re),
    bad_name: *[]const u8,
) BuildError!DFA {
    var nfa: NFA = .{ .a = a, .fragments = fragments };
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

    // State 0 = the start state
    try nfa.closure(&.{root}, &tmp, seen);
    {
        const owned = try a.dupe(u32, tmp.items);
        try keys.put(a, std.mem.sliceAsBytes(owned), 0);
        try sets.append(a, owned);
    }

    var i: usize = 0;
    while (i < sets.items.len) : (i += 1) {
        const cur = sets.items[i];
        // Accept: the rule with the smallest priority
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
    // The start state must not be accepting (otherwise the empty string matches and the lexer loops forever)
    if (accept.items[0] != ir.LexTables.no_accept) return error.EmptyToken;
    return .{ .trans = trans.items, .accept = accept.items, .n_states = @intCast(sets.items.len) };
}

test "DFA longest match and priority" {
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
    const dfa = try buildDFA(a, &rules, &frags, &bad);
    // Walking "<=": the first step accepts LT, the second accepts LE
    const s1 = dfa.trans['<'];
    try std.testing.expectEqual(@as(ir.TokenKind, 2), dfa.accept[s1]);
    const s2 = dfa.trans[s1 * 256 + '='];
    try std.testing.expectEqual(@as(ir.TokenKind, 3), dfa.accept[s2]);
}
