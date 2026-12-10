//! lexer.zig — Table-driven lexer: longest match over ir.LexTables (a DFA).
//!
//! Lossless: every skipped span (whitespace, comments) is recorded as one Trivia and attached to the token that follows it;
//! trivia at end of file is attached to the EOF token. Concatenating trivia and tokens in order therefore equals the original source.

const std = @import("std");
const ir = @import("ir.zig");

pub const Token = struct {
    kind: ir.TokenKind,
    /// Byte range [start, end)
    start: u32,
    end: u32,
    /// Range of leading trivia inside LexResult.trivia
    trivia_start: u32,
    trivia_len: u32,
};

pub const Trivia = struct { kind: ir.TokenKind, start: u32, end: u32 };

pub const LexResult = struct {
    tokens: []const Token,
    trivia: []const Trivia,
    /// Number of unrecognized bytes (each becomes a token with kind = tok_lex_error)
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
        // Longest match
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
            // Unrecognized: consume one UTF-8 character and emit an error token (the parser reports an error here)
            kind = ir.tok_lex_error;
            const n = std.unicode.utf8ByteSequenceLength(src[pos]) catch 1;
            end = @min(src.len, pos + n);
            n_errors += 1;
        }

        if (kind != ir.tok_lex_error and t.skip[kind]) {
            try trivia.append(a, .{ .kind = kind, .start = @intCast(pos), .end = @intCast(end) });
        } else {
            if (t.keyword_base) |kb| if (kind == kb) {
                if (t.keywordKind(src[pos..end])) |kw| kind = kw;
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

/// Byte offset → 1-based (line, column).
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
