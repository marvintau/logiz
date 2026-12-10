//! zhdl frontend: a grammar-driven parser (PEG + Pratt) that produces a lossless CST.
//!
//!   const g = try zhdl.gramc.compile(arena, gram_src, &diag);   // .gram → Grammar IR
//!   const res = try zhdl.engine.parse(arena, &g, sv_src, .{});   // lex + parse + CST
//!   try res.cst.?.dump(writer);
//!
//! The full pipeline, including the preprocessor, is in frontend.zig (preproc → lexer → engine).

pub const ir = @import("ir.zig");
pub const lexgen = @import("lexgen.zig");
pub const lexer = @import("lexer.zig");
pub const gramc = @import("gramc.zig");
pub const engine = @import("engine.zig");
pub const cst = @import("cst.zig");
pub const ast = @import("ast.zig");
pub const sem = @import("sem.zig");
pub const hooks = @import("hooks.zig");
pub const sv_hooks = @import("sv_hooks.zig");
pub const preproc = @import("preproc.zig");
pub const frontend = @import("frontend.zig");
pub const emit_zig = @import("emit_zig.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
