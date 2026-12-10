//! sv_parser.zig — The SV parser generated at build time from grammars/sv_subset.gram.
//!
//! Pipeline (see build.zig):
//!   1. gramc grammars/sv_subset.gram --emit-zig <cache>/sv_subset_ir.zig    grammar → pure-data IR
//!   2. This module @import("sv_subset_ir") to obtain the comptime constant `grammar`
//!   3. zhdl.engine.Generated(&grammar) emits a specialized function for each rule and each expression at comptime
//!
//! Used the same way as the interpreter, except the grammar does not need to be compiled at runtime:
//!   const res = try sv_parser.Parser.parse(arena, src, .{});

const zhdl = @import("zhdl");
const data = @import("sv_subset_ir");

/// Grammar IR known at comptime (field-for-field identical to gramc.compile(sv_subset.gram) at runtime)
pub const grammar: *const zhdl.ir.Grammar = &data.grammar;

/// The generated parser
pub const Parser = zhdl.engine.Generated(grammar);
