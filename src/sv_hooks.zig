//! sv_hooks.zig — Minimal host hooks for SystemVerilog.
//!
//! Only one is implemented: is_type_name. Before parsing, the token stream is scanned once, cheaply,
//! collecting the NAME in `typedef ... NAME ;` and `parameter type NAME`. The result is a read-only set, so the hook is a pure function.
//! Limitation: types brought in by `import pkg::*` are invisible. Those parse as neutral nodes and are left for the semantic layer to decide
//! (this is the "neutral CST + semantic-layer decision" strategy Marv chose; the hook is only a nicety on top).
//!
//! It looks tokens up in the grammar by name ("'typedef'", "Ident", …) and never hardcodes a TokenKind number.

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
                // typedef <type> NAME [dims] ;  —— take the last Ident at depth 0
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
