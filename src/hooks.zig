//! hooks.zig — Semantic-predicate hooks: the only way the engine calls into host code.
//!
//! When the grammar writes `&{ is_type_name(peek) }`, the engine calls Hooks.call("is_type_name", view, 0).
//! Rule: a hook must be a pure function (it may depend only on the token position and immutable host state).
//! It must not consume input or modify parser state — otherwise backtracking and memoization break.

const std = @import("std");
const ir = @import("ir.zig");
const lexer = @import("lexer.zig");

/// The read-only view a hook sees.
pub const TokenView = struct {
    g: *const ir.Grammar,
    src: []const u8,
    tokens: []const lexer.Token,
    /// Current position: the first token not yet consumed
    pos: u32,

    pub fn peek(v: TokenView, n: u32) lexer.Token {
        const i = @min(v.pos + n, @as(u32, @intCast(v.tokens.len - 1))); // past the end, stay on EOF
        return v.tokens[i];
    }
    pub fn text(v: TokenView, t: lexer.Token) []const u8 {
        return v.src[t.start..t.end];
    }
};

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, name: []const u8, view: TokenView, peek: u8) bool = alwaysFalse,

    /// No language knowledge: every hook returns false. The grammar must still parse correctly in that case.
    pub const none: Hooks = .{};

    fn alwaysFalse(_: ?*anyopaque, _: []const u8, _: TokenView, _: u8) bool {
        return false;
    }
};
