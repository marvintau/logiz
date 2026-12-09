//! hooks.zig — 语义谓词钩子：引擎调用宿主代码的唯一入口。
//!
//! 文法里写 `&{ is_type_name(peek) }`，引擎就调用 Hooks.call("is_type_name", view, 0)。
//! 规则：钩子必须是纯函数（只依赖 token 位置和不可变的宿主状态），
//! 不能消耗输入，也不能修改解析器状态——否则回溯和 memo 会出错。

const std = @import("std");
const ir = @import("ir.zig");
const lexer = @import("lexer.zig");

/// 钩子看到的只读视图。
pub const TokenView = struct {
    g: *const ir.Grammar,
    src: []const u8,
    tokens: []const lexer.Token,
    /// 当前位置：第一个尚未消耗的 token
    pos: u32,

    pub fn peek(v: TokenView, n: u32) lexer.Token {
        const i = @min(v.pos + n, @as(u32, @intCast(v.tokens.len - 1))); // 越界就停在 EOF
        return v.tokens[i];
    }
    pub fn text(v: TokenView, t: lexer.Token) []const u8 {
        return v.src[t.start..t.end];
    }
};

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, name: []const u8, view: TokenView, peek: u8) bool = alwaysFalse,

    /// 没有任何语言知识：所有钩子都返回 false。文法必须在这种情况下仍能正确解析。
    pub const none: Hooks = .{};

    fn alwaysFalse(_: ?*anyopaque, _: []const u8, _: TokenView, _: u8) bool {
        return false;
    }
};
