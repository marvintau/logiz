//! interp_sketch.zig — interpreter skeleton (only to show that the shape of grammar_ir is enough; this is not a real engine)
//!
//! Implemented so far: token / rule / seq / choice / star / plus / opt / and / not,
//! plus "an event log that is truncated on backtrack". Left out: cut, expect, hook, field, node, Pratt, memo, and error recovery.

const std = @import("std");
const ir = @import("grammar_ir.zig");

pub const Event = union(enum) {
    token: u32, // token index
    // start_node / finish_node omitted for now
};

pub const Interp = struct {
    g: *const ir.Grammar,
    toks: []const ir.TokenKind,
    pos: u32 = 0,
    /// Farthest failure position, used when reporting errors.
    far: u32 = 0,
    events: [256]Event = undefined,
    n_events: u32 = 0,

    fn fail(self: *Interp) bool {
        if (self.pos > self.far) self.far = self.pos;
        return false;
    }

    pub fn run(self: *Interp, e: ir.ExprId) bool {
        switch (self.g.expr(e)) {
            .empty => return true,
            .any_token => {
                if (self.pos >= self.toks.len) return self.fail();
                self.events[self.n_events] = .{ .token = self.pos };
                self.n_events += 1;
                self.pos += 1;
                return true;
            },
            .token => |k| {
                if (self.pos < self.toks.len and self.toks[self.pos] == k) {
                    self.events[self.n_events] = .{ .token = self.pos };
                    self.n_events += 1;
                    self.pos += 1;
                    return true;
                }
                return self.fail();
            },
            .rule => |r| return self.run(self.g.rule(r).body),
            .seq => |rg| {
                const save = .{ self.pos, self.n_events };
                for (self.g.list(rg)) |sub| {
                    if (!self.run(sub)) {
                        self.pos = save[0];
                        self.n_events = save[1]; // backtrack = truncate the event log
                        return false;
                    }
                }
                return true;
            },
            .choice => |rg| {
                for (self.g.list(rg)) |alt| if (self.run(alt)) return true;
                return false;
            },
            .star => |sub| {
                while (true) {
                    const before = self.pos;
                    if (!self.run(sub) or self.pos == before) break;
                }
                return true;
            },
            .plus => |sub| {
                if (!self.run(sub)) return false;
                while (true) {
                    const before = self.pos;
                    if (!self.run(sub) or self.pos == before) break;
                }
                return true;
            },
            .opt => |sub| {
                _ = self.run(sub);
                return true;
            },
            .and_pred => |sub| {
                const save = .{ self.pos, self.n_events };
                const ok = self.run(sub);
                self.pos = save[0];
                self.n_events = save[1];
                return ok;
            },
            .not_pred => |sub| {
                const save = .{ self.pos, self.n_events };
                const ok = self.run(sub);
                self.pos = save[0];
                self.n_events = save[1];
                return if (ok) self.fail() else true;
            },
            else => @panic("sketch: not implemented"),
        }
    }
};

test "S <- 'a' ('b' / 'c')*  'd'" {
    const A: ir.TokenKind = @fromBackingInt(@intCast(1));
    const B: ir.TokenKind = @fromBackingInt(@intCast(2));
    const C: ir.TokenKind = @fromBackingInt(@intCast(3));
    const D: ir.TokenKind = @fromBackingInt(@intCast(4));
    // Expression indices: 0:'a' 1:'b' 2:'c' 3:'d' 4:choice(1,2) 5:star(4) 6:seq(0,5,3)
    const exprs = [_]ir.Expr{
        .{ .token = A },
        .{ .token = B },
        .{ .token = C },
        .{ .token = D },
        .{ .choice = .{ .start = 0, .len = 2 } },
        .{ .star = @fromBackingInt(@intCast(4)) },
        .{ .seq = .{ .start = 2, .len = 3 } },
    };
    const lists = [_]ir.ExprId{
        @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(2)), // the two alternatives of the choice
        @fromBackingInt(@intCast(0)), @fromBackingInt(@intCast(5)), @fromBackingInt(@intCast(3)), // the three items of the seq
    };
    const rules = [_]ir.Rule{.{
        .name = .none,
        .body = @fromBackingInt(@intCast(6)),
        .node_kind = null,
        .flags = .{},
    }};
    const g: ir.Grammar = .{
        .name = .none,
        .start = @fromBackingInt(@intCast(0)),
        .exprs = &exprs,
        .expr_lists = &lists,
        .rules = &rules,
        .hook_args = &.{},
        .hooks = &.{},
        .token_lists = &.{},
        .pratt_tables = &.{},
        .pratt_levels = &.{},
        .pratt_entries = &.{},
        .lexer = .{ .rules = &.{}, .keyword_base = @fromBackingInt(@intCast(0)), .keywords = &.{}, .puncts = &.{} },
        .strings = "",
        .token_names = &.{},
        .node_names = &.{},
        .field_names = &.{},
    };

    const ok_in = [_]ir.TokenKind{ A, B, C, B, D };
    var p1 = Interp{ .g = &g, .toks = &ok_in };
    try std.testing.expect(p1.run(g.rule(g.start).body));
    try std.testing.expectEqual(@as(u32, 5), p1.pos);

    const bad_in = [_]ir.TokenKind{ A, B, A };
    var p2 = Interp{ .g = &g, .toks = &bad_in };
    try std.testing.expect(!p2.run(g.rule(g.start).body));
    try std.testing.expectEqual(@as(u32, 2), p2.far); // farthest failure: the 3rd token
}
