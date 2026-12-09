//! lexer.zig — 表驱动的词法器：在 ir.LexTables（DFA）上做最长匹配。
//!
//! 无损：每个被 skip 的片段（空白、注释）记成一条 Trivia，挂在它后面那个 token 上；
//! 文件末尾的 trivia 挂在 EOF token 上。所以 trivia + token 按顺序拼接 == 原文。

const std = @import("std");
const ir = @import("ir.zig");

pub const Token = struct {
    kind: ir.TokenKind,
    /// 字节区间 [start, end)
    start: u32,
    end: u32,
    /// 前导 trivia 在 LexResult.trivia 里的区间
    trivia_start: u32,
    trivia_len: u32,
};

pub const Trivia = struct { kind: ir.TokenKind, start: u32, end: u32 };

pub const LexResult = struct {
    tokens: []const Token,
    trivia: []const Trivia,
    /// 无法识别的字节个数（每个都会变成一个 kind = tok_lex_error 的 token）
    n_errors: u32,
};

pub fn lex(a: std.mem.Allocator, g: *const ir.Grammar, src: []const u8) !LexResult {
    const t = &g.lex;
    var tokens: std.ArrayList(Token) = .empty;
    var trivia: std.ArrayList(Trivia) = .empty;
    var n_errors: u32 = 0;
    var trivia_start: u32 = 0;

    var pos: usize = 0;
    while (pos < src.len) {
        // 最长匹配
        var state: u32 = 0;
        var i = pos;
        var last_end: ?usize = null;
        var last_kind: ir.TokenKind = 0;
        while (i < src.len) {
            const nx = t.trans[@as(usize, state) * 256 + src[i]];
            if (nx == ir.LexTables.dead) break;
            state = nx;
            i += 1;
            if (t.accept[state] != ir.LexTables.no_accept) {
                last_end = i;
                last_kind = t.accept[state];
            }
        }
        var kind: ir.TokenKind = undefined;
        var end: usize = undefined;
        if (last_end) |e| {
            kind = last_kind;
            end = e;
        } else {
            // 无法识别：吃掉一个 UTF-8 字符，产出错误 token（解析器会在这里报错）
            kind = ir.tok_lex_error;
            const n = std.unicode.utf8ByteSequenceLength(src[pos]) catch 1;
            end = @min(src.len, pos + n);
            n_errors += 1;
        }

        if (kind != ir.tok_lex_error and t.skip[kind]) {
            try trivia.append(a, .{ .kind = kind, .start = @intCast(pos), .end = @intCast(end) });
        } else {
            if (t.keyword_base) |kb| if (kind == kb) {
                if (t.keywords.get(src[pos..end])) |kw| kind = kw;
            };
            const tl: u32 = @intCast(trivia.items.len);
            try tokens.append(a, .{
                .kind = kind,
                .start = @intCast(pos),
                .end = @intCast(end),
                .trivia_start = trivia_start,
                .trivia_len = tl - trivia_start,
            });
            trivia_start = tl;
        }
        pos = end;
    }
    const tl: u32 = @intCast(trivia.items.len);
    try tokens.append(a, .{
        .kind = ir.tok_eof,
        .start = @intCast(src.len),
        .end = @intCast(src.len),
        .trivia_start = trivia_start,
        .trivia_len = tl - trivia_start,
    });
    return .{ .tokens = tokens.items, .trivia = trivia.items, .n_errors = n_errors };
}

/// 字节偏移 → 1 起算的 (行, 列)。
pub fn lineCol(src: []const u8, off: u32) struct { line: u32, col: u32 } {
    var line: u32 = 1;
    var col: u32 = 1;
    for (src[0..@min(off, src.len)]) |c| {
        if (c == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ .line = line, .col = col };
}
