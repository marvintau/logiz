//! sv_parser.zig — 由 grammars/sv_subset.gram 在构建时生成的 SV 解析器。
//!
//! 流程（见 build.zig）：
//!   1. gramc grammars/sv_subset.gram --emit-zig <cache>/sv_subset_ir.zig    文法 → 纯数据 IR
//!   2. 本模块 @import("sv_subset_ir") 拿到 comptime 常量 `grammar`
//!   3. zhdl.engine.Generated(&grammar) 在 comptime 为每条规则、每个表达式生成专门的函数
//!
//! 用法和解释器一样，只是不需要在运行时编译文法：
//!   const res = try sv_parser.Parser.parse(arena, src, .{});

const zhdl = @import("zhdl");
const data = @import("sv_subset_ir");

/// comptime 已知的 Grammar IR（与运行时 gramc.compile(sv_subset.gram) 的结果逐字段相同）
pub const grammar: *const zhdl.ir.Grammar = &data.grammar;

/// 生成的解析器
pub const Parser = zhdl.engine.Generated(grammar);
