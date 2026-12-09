//! sv_hooks.zig — SystemVerilog 的最小宿主钩子。
//!
//! 只实现一个：is_type_name。做法是在解析前对 token 流做一次便宜的预扫描，
//! 收集 `typedef ... NAME ;` 与 `parameter type NAME` 里的 NAME。结果是只读集合，钩子因此是纯函数。
//! 局限：看不到 `import pkg::*` 带进来的类型——那种情况解析成中性节点，交给语义层裁决
//! （这就是 Marv 选定的"中性 CST + 语义层裁决"策略；钩子只是锦上添花）。
//!
//! 注意它只按 token 名（"'typedef'"、"Ident"……）查文法，不硬编码任何 TokenKind 数值。

const std = @import("std");
const ir = @import("ir.zig");
const lexer = @import("lexer.zig");
const hooks = @import("hooks.zig");

pub const TypeNamePrescan = struct {
    names: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(a: std.mem.Allocator, g: *const ir.Grammar, src: []const u8, lx: lexer.LexResult) !TypeNamePrescan {
        var self: TypeNamePrescan = .{};
        const k_typedef = g.tokenKind("'typedef'") orelse return self;
        const k_type = g.tokenKind("'type'");
        const k_ident = g.tokenKind("Ident") orelse return self;
        const k_semi = g.tokenKind("';'") orelse return self;
        const opens = [_]?ir.TokenKind{ g.tokenKind("'('"), g.tokenKind("'['"), g.tokenKind("'{'") };
        const closes = [_]?ir.TokenKind{ g.tokenKind("')'"), g.tokenKind("']'"), g.tokenKind("'}'") };

        const toks = lx.tokens;
        var i: usize = 0;
        while (i < toks.len) : (i += 1) {
            if (toks[i].kind == k_typedef) {
                // typedef <type> NAME [dims] ;  —— 取深度 0 处最后一个 Ident
                var depth: i32 = 0;
                var last: ?lexer.Token = null;
                var j = i + 1;
                while (j < toks.len and toks[j].kind != ir.tok_eof) : (j += 1) {
                    const k = toks[j].kind;
                    for (opens) |o| if (o != null and k == o.?) {
                        depth += 1;
                    };
                    for (closes) |cl| if (cl != null and k == cl.?) {
                        depth -= 1;
                    };
                    if (depth == 0 and k == k_semi) break;
                    if (depth == 0 and k == k_ident) last = toks[j];
                }
                if (last) |t| try self.names.put(a, src[t.start..t.end], {});
                i = j;
            } else if (k_type != null and toks[i].kind == k_type.? and i + 1 < toks.len and toks[i + 1].kind == k_ident) {
                const t = toks[i + 1];
                try self.names.put(a, src[t.start..t.end], {});
            }
        }
        return self;
    }

    pub fn hooksFor(self: *TypeNamePrescan) hooks.Hooks {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: ?*anyopaque, name: []const u8, view: hooks.TokenView, peek: u8) bool {
        const self: *TypeNamePrescan = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.eql(u8, name, "is_type_name")) return false;
        const t = view.peek(peek);
        return self.names.contains(view.text(t));
    }
};
