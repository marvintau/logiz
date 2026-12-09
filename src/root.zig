//! zhdl 前端：由文法驱动的解析器（PEG + Pratt），输出无损 CST。
//!
//!   const g = try zhdl.gramc.compile(arena, gram_src, &diag);   // .gram → Grammar IR
//!   const res = try zhdl.engine.parse(arena, &g, sv_src, .{});   // 词法 + 解析 + CST
//!   try res.cst.?.dump(writer);
//!
//! 带预处理器的完整流程见 frontend.zig（preproc → lexer → engine）。

pub const ir = @import("ir.zig");
pub const lexgen = @import("lexgen.zig");
pub const lexer = @import("lexer.zig");
pub const gramc = @import("gramc.zig");
pub const engine = @import("engine.zig");
pub const cst = @import("cst.zig");
pub const hooks = @import("hooks.zig");
pub const sv_hooks = @import("sv_hooks.zig");
pub const preproc = @import("preproc.zig");
pub const frontend = @import("frontend.zig");
pub const emit_zig = @import("emit_zig.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
