//! cst.zig — memory-layout sketch for a lossless CST (v0.1)
//!
//! Lossless means that concatenating every token, together with its leading trivia, in order
//! yields the original text (after preprocessing).
//! The tree itself stores neither trivia nor text: only token indices. Text is always
//! taken from the SourceMap / source buffer.
//!
//! The layout is a data-oriented flat array, rather than a pile of pointers to small objects:
//!   - The parser first emits a stream of "events" (start_node / token / finish_node). Backtracking
//!     simply truncates the event log, and once the parse succeeds the events are built into the
//!     arrays below in one shot (the same idea as rust-analyzer's rowan).
//!   - The later CST→AST lowering is a read-only walk, and the arrays are cache-friendly.

const std = @import("std");
const ir = @import("grammar_ir.zig");

pub const FileId = enum(u16) { _ };

/// Source position (half-open interval [start, end)), a byte offset into the source file
/// that corresponds to the post-preprocessing token stream.
pub const Span = extern struct {
    file: FileId,
    _pad: u16 = 0,
    start: u32,
    end: u32,
};

pub const TriviaKind = enum(u8) { whitespace, line_comment, block_comment, directive };

pub const Trivia = extern struct {
    kind: TriviaKind,
    _pad: [3]u8 = .{ 0, 0, 0 },
    start: u32,
    end: u32,
};

pub const Token = extern struct {
    kind: ir.TokenKind,
    flags: u16 = 0, // e.g. from_macro
    /// Spelling location: which file, and which span of it.
    file: FileId,
    _pad: u16 = 0,
    start: u32,
    end: u32,
    /// Range of leading trivia in Cst.trivia. Trivia belongs to the token that follows it.
    trivia_start: u32,
    trivia_len: u32,
    /// Macro-expansion info: 0 = not produced by macro expansion; otherwise an index into
    /// SourceMap.expansions (the call site of `FOO(x), used to print "in expansion of macro FOO").
    expansion: u32 = 0,
};

pub const ChildTag = enum(u1) { node, token };

/// A child reference: either nodes[index] or tokens[index].
pub const Child = packed struct(u32) {
    tag: ChildTag,
    index: u31,
};

pub const Node = extern struct {
    kind: ir.NodeKind,
    _pad: u16 = 0,
    /// Range of this node's children in Cst.children / Cst.child_fields (the two arrays are parallel).
    first_child: u32,
    child_count: u32,
    /// Closed token-index interval [first_token, last_token] covered by this node (first > last when the node is empty).
    first_token: u32,
    last_token: u32,
};

pub const Diagnostic = struct {
    span: Span,
    /// Something like "expected X, found Y", produced from the farthest failure and the label.
    message: []const u8,
};

pub const Cst = struct {
    tokens: []const Token,
    trivia: []const Trivia,
    nodes: []const Node, // the root is placed last (postorder): the parser naturally finishes nodes in this order
    children: []const Child,
    child_fields: []const ir.FieldId, // parallel to children; none = no field name
    diagnostics: []const Diagnostic,

    pub fn root(self: *const Cst) u32 {
        return @intCast(self.nodes.len - 1);
    }

    /// Fetch a child by field name (a linear scan; nodes have few children, so this is enough).
    pub fn childByField(self: *const Cst, n: u32, f: ir.FieldId) ?Child {
        const node = self.nodes[n];
        const cs = self.children[node.first_child..][0..node.child_count];
        const fs = self.child_fields[node.first_child..][0..node.child_count];
        for (cs, fs) |c, fid| if (fid == f) return c;
        return null;
    }

    /// Lossless reconstruction: write (leading trivia + token text) for [first_token..last_token], in order.
    /// sources[file] is that file's bytes.
    pub fn writeText(self: *const Cst, n: u32, sources: []const []const u8, w: *std.Io.Writer) !void {
        const node = self.nodes[n];
        var i = node.first_token;
        while (i <= node.last_token) : (i += 1) {
            const t = self.tokens[i];
            for (self.trivia[t.trivia_start..][0..t.trivia_len]) |tv| {
                try w.writeAll(sources[@backingInt(t.file)][tv.start..tv.end]);
            }
            try w.writeAll(sources[@backingInt(t.file)][t.start..t.end]);
        }
    }
};

comptime {
    // Memory budget: Token is 28 bytes, Node 20 bytes, Child 4 bytes.
    // A file of 1M tokens ≈ 28MB (tokens) + a few MB (nodes/children).
    std.debug.assert(@sizeOf(Token) == 28);
    std.debug.assert(@sizeOf(Node) == 20);
    std.debug.assert(@sizeOf(Child) == 4);
}

test "lossless round trip: trivia + tokens reproduce the source" {
    const src = "wire  a; // c\nwire b;";
    const sources = [_][]const u8{src};
    const f: FileId = @fromBackingInt(@intCast(0));
    const k1: ir.TokenKind = @fromBackingInt(@intCast(1));
    const tv = [_]Trivia{
        .{ .kind = .whitespace, .start = 4, .end = 6 }, // "  " before a
        .{ .kind = .whitespace, .start = 8, .end = 9 }, // " " before the second wire
        .{ .kind = .line_comment, .start = 9, .end = 13 }, //                 "// c"
        .{ .kind = .whitespace, .start = 13, .end = 14 }, //                "\n"
        .{ .kind = .whitespace, .start = 18, .end = 19 }, // " " before b
    };
    const toks = [_]Token{
        .{ .kind = k1, .file = f, .start = 0, .end = 4, .trivia_start = 0, .trivia_len = 0 },
        .{ .kind = k1, .file = f, .start = 6, .end = 7, .trivia_start = 0, .trivia_len = 1 },
        .{ .kind = k1, .file = f, .start = 7, .end = 8, .trivia_start = 1, .trivia_len = 0 },
        .{ .kind = k1, .file = f, .start = 14, .end = 18, .trivia_start = 1, .trivia_len = 3 },
        .{ .kind = k1, .file = f, .start = 19, .end = 20, .trivia_start = 4, .trivia_len = 1 },
        .{ .kind = k1, .file = f, .start = 20, .end = 21, .trivia_start = 5, .trivia_len = 0 },
    };
    const nodes = [_]Node{.{ .kind = @fromBackingInt(@intCast(1)), .first_child = 0, .child_count = 0, .first_token = 0, .last_token = 5 }};
    const tree: Cst = .{
        .tokens = &toks,
        .trivia = &tv,
        .nodes = &nodes,
        .children = &.{},
        .child_fields = &.{},
        .diagnostics = &.{},
    };
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try tree.writeText(tree.root(), &sources, &w);
    try std.testing.expectEqualStrings(src, w.buffered());
}
