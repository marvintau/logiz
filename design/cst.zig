//! cst.zig — 无损 CST 的内存布局草图 (v0.1)
//!
//! 无损 = 把所有 token（连同前导 trivia）按顺序拼起来，就是（预处理之后的）原文。
//! 树本身不存 trivia，也不存文本：只存 token 下标。文本永远从 SourceMap/源缓冲取。
//!
//! 布局是"数据导向"的扁平数组，而不是一堆小对象指针：
//!   - 解析器先产出一串"事件"（start_node / token / finish_node），回溯时直接截断事件日志，
//!     解析成功后再一次性 build 成下面的数组（和 rust-analyzer 的 rowan 思路一样）。
//!   - 之后的 CST→AST 降级只做只读遍历，数组很缓存友好。

const std = @import("std");
const ir = @import("grammar_ir.zig");

pub const FileId = enum(u16) { _ };

/// 源位置（半开区间 [start, end)），字节偏移，指向"预处理后"的 token 流所对应的源文件。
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
    flags: u16 = 0, // 如 from_macro
    /// 词义位置（spelling）：在哪个文件的哪段。
    file: FileId,
    _pad: u16 = 0,
    start: u32,
    end: u32,
    /// 前导 trivia 在 Cst.trivia 中的区间。trivia 归属于"它后面"的那个 token。
    trivia_start: u32,
    trivia_len: u32,
    /// 宏展开信息：0 = 不是宏展开产生的；否则是 SourceMap.expansions 的下标
    /// （记录 `FOO(x) 的调用点，用于报错时打印 "in expansion of macro FOO"）。
    expansion: u32 = 0,
};

pub const ChildTag = enum(u1) { node, token };

/// 一个子节点引用：要么是 nodes[index]，要么是 tokens[index]。
pub const Child = packed struct(u32) {
    tag: ChildTag,
    index: u31,
};

pub const Node = extern struct {
    kind: ir.NodeKind,
    _pad: u16 = 0,
    /// 子节点在 Cst.children / Cst.child_fields 里的区间（两者平行）。
    first_child: u32,
    child_count: u32,
    /// 该节点覆盖的 token 下标闭区间 [first_token, last_token]（空节点时 first > last）。
    first_token: u32,
    last_token: u32,
};

pub const Diagnostic = struct {
    span: Span,
    /// "expected X, found Y" 之类；由 farthest-failure 与 label 生成。
    message: []const u8,
};

pub const Cst = struct {
    tokens: []const Token,
    trivia: []const Trivia,
    nodes: []const Node, // 根节点放在最后（后序）：解析器天然按这个顺序结束节点
    children: []const Child,
    child_fields: []const ir.FieldId, // 与 children 平行；none = 没有字段名
    diagnostics: []const Diagnostic,

    pub fn root(self: *const Cst) u32 {
        return @intCast(self.nodes.len - 1);
    }

    /// 按字段名取子节点（线性扫描；子节点数很少，够用）。
    pub fn childByField(self: *const Cst, n: u32, f: ir.FieldId) ?Child {
        const node = self.nodes[n];
        const cs = self.children[node.first_child..][0..node.child_count];
        const fs = self.child_fields[node.first_child..][0..node.child_count];
        for (cs, fs) |c, fid| if (fid == f) return c;
        return null;
    }

    /// 无损还原：把 [first_token..last_token] 的（前导 trivia + token 文本）按序写出。
    /// sources[file] 是该文件的字节内容。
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
    // 内存预算：Token 28 字节，Node 20 字节，Child 4 字节。
    // 1M 个 token 的文件 ≈ 28MB(tokens) + 若干 MB(nodes/children)。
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
        .{ .kind = .whitespace, .start = 4, .end = 6 }, // a 之前的 "  "
        .{ .kind = .whitespace, .start = 8, .end = 9 }, // 第二个 wire 之前：" "
        .{ .kind = .line_comment, .start = 9, .end = 13 }, //                 "// c"
        .{ .kind = .whitespace, .start = 13, .end = 14 }, //                "\n"
        .{ .kind = .whitespace, .start = 18, .end = 19 }, // b 之前的 " "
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
