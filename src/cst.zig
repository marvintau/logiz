//! cst.zig — Lossless CST: built from parse events, printed (dump), and reconstructed byte for byte (round-trip).
//!
//! The parser does not build the tree directly. It appends to a flat "event log":
//!     open(kind) … token(i) … close
//! Backtracking means truncating the log back to a saved point, so it is nearly free (the same idea as rust-analyzer).
//! After a successful parse, build() turns the log into a flat-array tree in one pass.
//!
//! The tree stores no text, only token indices; text is always taken from slices of the source.

const std = @import("std");
const ir = @import("ir.zig");
const lexer = @import("lexer.zig");

pub const Event = struct {
    tag: enum(u8) { open, close, token },
    /// open: whether this node carries @elide
    elide: bool = false,
    field: ir.FieldId = ir.field_none,
    /// open: NodeKind; token: token index; close: unused
    value: u32 = 0,
};

pub const Child = struct {
    is_token: bool,
    /// is_token ? index into tokens : index into nodes
    index: u32,
    field: ir.FieldId,
};

pub const Node = struct {
    kind: ir.NodeKind,
    first_child: u32,
    child_count: u32,
    /// Closed interval of tokens covered
    first_token: u32,
    last_token: u32,
};

pub const Cst = struct {
    g: *const ir.Grammar,
    src: []const u8,
    tokens: []const lexer.Token,
    trivia: []const lexer.Trivia,
    nodes: []const Node,
    children: []const Child,
    root: u32,

    pub fn kids(c: *const Cst, n: u32) []const Child {
        const nd = c.nodes[n];
        return c.children[nd.first_child..][0..nd.child_count];
    }
    pub fn kindName(c: *const Cst, n: u32) []const u8 {
        return c.g.node_names[c.nodes[n].kind];
    }
    pub fn tokenText(c: *const Cst, t: u32) []const u8 {
        const tk = c.tokens[t];
        return c.src[tk.start..tk.end];
    }
    /// First child node or token with the given field name.
    pub fn childByField(c: *const Cst, n: u32, name: []const u8) ?Child {
        const f = c.g.fieldId(name) orelse return null;
        for (c.kids(n)) |ch| if (ch.field == f) return ch;
        return null;
    }
    /// First child node of the given kind.
    pub fn childByKind(c: *const Cst, n: u32, kind: []const u8) ?u32 {
        for (c.kids(n)) |ch| if (!ch.is_token and std.mem.eql(u8, c.kindName(ch.index), kind)) return ch.index;
        return null;
    }
    /// Depth-first search for the first node of the given kind.
    pub fn findKind(c: *const Cst, n: u32, kind: []const u8) ?u32 {
        if (std.mem.eql(u8, c.kindName(n), kind)) return n;
        for (c.kids(n)) |ch| if (!ch.is_token) if (c.findKind(ch.index, kind)) |x| return x;
        return null;
    }

    /// Write (trivia + token text) in CST traversal order. On the root this equals the original source.
    pub fn writeText(c: *const Cst, n: u32, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (c.kids(n)) |ch| {
            if (ch.is_token) {
                const t = c.tokens[ch.index];
                for (c.trivia[t.trivia_start..][0..t.trivia_len]) |tv| try w.writeAll(c.src[tv.start..tv.end]);
                try w.writeAll(c.src[t.start..t.end]);
            } else try c.writeText(ch.index, w);
        }
    }

    /// Lossless check: the byte stream reconstructed from the CST matches the source byte for byte.
    pub fn roundTrip(c: *const Cst, a: std.mem.Allocator) !bool {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try c.writeText(c.root, &out.writer);
        return std.mem.eql(u8, out.written(), c.src);
    }

    /// Indented tree dump.
    pub fn dump(c: *const Cst, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try c.dumpNode(w, c.root, 0, ir.field_none);
    }
    fn indent(w: *std.Io.Writer, depth: u32) !void {
        for (0..depth) |_| try w.writeAll("  ");
    }
    fn dumpNode(c: *const Cst, w: *std.Io.Writer, n: u32, depth: u32, field: ir.FieldId) std.Io.Writer.Error!void {
        try indent(w, depth);
        if (field != ir.field_none) try w.print("{s}: ", .{c.g.field_names[field]});
        try w.print("{s}\n", .{c.kindName(n)});
        for (c.kids(n)) |ch| {
            if (ch.is_token) {
                const t = c.tokens[ch.index];
                if (t.kind == ir.tok_eof) continue; // EOF exists only to carry end-of-file trivia; do not print it
                try indent(w, depth + 1);
                if (ch.field != ir.field_none) try w.print("{s}: ", .{c.g.field_names[ch.field]});
                const name = c.g.token_names[t.kind];
                if (name[0] == '\'') try w.print("{s}\n", .{name}) else try w.print("{s} \"{s}\"\n", .{ name, c.tokenText(ch.index) });
            } else try c.dumpNode(w, ch.index, depth + 1, ch.field);
        }
    }
};

/// Event log → flat tree. Empty nodes (no children) are dropped; an @elide node with a single child is replaced by that child.
pub fn build(a: std.mem.Allocator, g: *const ir.Grammar, src: []const u8, lx: lexer.LexResult, events: []const Event) !?Cst {
    const Frame = struct {
        kind: ir.NodeKind,
        elide: bool,
        field: ir.FieldId,
        kids: std.ArrayList(Child) = .empty,
    };
    var nodes: std.ArrayList(Node) = .empty;
    var children: std.ArrayList(Child) = .empty;
    var stack: std.ArrayList(Frame) = .empty;
    try stack.append(a, .{ .kind = 0, .elide = false, .field = 0 }); // synthetic root

    for (events) |ev| switch (ev.tag) {
        .open => try stack.append(a, .{ .kind = @intCast(ev.value), .elide = ev.elide, .field = ev.field }),
        .token => try stack.items[stack.items.len - 1].kids.append(a, .{ .is_token = true, .index = ev.value, .field = ev.field }),
        .close => {
            const f = stack.pop().?;
            const parent = &stack.items[stack.items.len - 1];
            if (f.kids.items.len == 0) continue;
            if (f.elide and f.kids.items.len == 1 and !f.kids.items[0].is_token) {
                var only = f.kids.items[0];
                if (f.field != ir.field_none) only.field = f.field;
                try parent.kids.append(a, only);
                continue;
            }
            const first_child: u32 = @intCast(children.items.len);
            try children.appendSlice(a, f.kids.items);
            const firstTok = struct {
                fn get(ns: []const Node, ch: Child) u32 {
                    return if (ch.is_token) ch.index else ns[ch.index].first_token;
                }
                fn last(ns: []const Node, ch: Child) u32 {
                    return if (ch.is_token) ch.index else ns[ch.index].last_token;
                }
            };
            try nodes.append(a, .{
                .kind = f.kind,
                .first_child = first_child,
                .child_count = @intCast(f.kids.items.len),
                .first_token = firstTok.get(nodes.items, f.kids.items[0]),
                .last_token = firstTok.last(nodes.items, f.kids.items[f.kids.items.len - 1]),
            });
            try parent.kids.append(a, .{ .is_token = false, .index = @intCast(nodes.items.len - 1), .field = f.field });
        },
    };
    const top = stack.items[0].kids.items;
    if (top.len != 1 or top[0].is_token) return null; // the start rule must produce exactly one root node
    return .{
        .g = g,
        .src = src,
        .tokens = lx.tokens,
        .trivia = lx.trivia,
        .nodes = nodes.items,
        .children = children.items,
        .root = top[0].index,
    };
}
