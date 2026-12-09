//! host_hooks.zig — 语义谓词钩子接口草图 (v0.1)
//!
//! 文法里写 `&{ is_type_name(peek) }`，解析引擎在运行到这里时调用宿主提供的函数。
//! 引擎本身不认识 SystemVerilog，钩子是"语言专属知识"进入引擎的唯一入口。
//!
//! 三条规则（保证 PEG 的回溯和 memo 仍然正确）：
//!   1. 纯函数：返回值只能依赖 (token 位置, 宿主持有的不可变快照)，不能因为被调用了几次而变。
//!   2. 钩子不能修改解析器状态，也不能"往符号表里写东西"。
//!      需要符号信息时，让宿主在解析之前预扫描（见下面的 TypeNamePrescan）。
//!   3. 钩子只能"看"token，不能消耗输入。

const std = @import("std");
const ir = @import("grammar_ir.zig");
const cst = @import("cst.zig");

/// 钩子看到的只读视图。
pub const TokenView = struct {
    tokens: []const cst.Token,
    sources: []const []const u8,
    /// 当前位置（尚未消耗的第一个 token 的下标）。
    pos: u32,

    pub fn peek(self: TokenView, n: u32) ?cst.Token {
        const i = self.pos + n;
        return if (i < self.tokens.len) self.tokens[i] else null;
    }
    pub fn text(self: TokenView, t: cst.Token) []const u8 {
        return self.sources[@intFromEnum(t.file)][t.start..t.end];
    }
};

/// 引擎 → 宿主的调用约定：用函数指针（vtable）而不是 comptime 泛型，
/// 这样解释器（运行时）和 comptime 生成的解析器都能用同一个接口。
pub const HostHooks = struct {
    ctx: *anyopaque,
    /// hook：钩子 id（对应文法里 hooks { } 的声明顺序）；args：已解析好的参数 token 下标。
    call: *const fn (ctx: *anyopaque, hook: ir.HookId, view: TokenView, args: []const u32) bool,

    /// 没有任何语言知识时的默认实现：所有钩子都返回 false。
    pub const none: HostHooks = .{ .ctx = undefined, .call = alwaysFalse };

    fn alwaysFalse(_: *anyopaque, _: ir.HookId, _: TokenView, _: []const u32) bool {
        return false;
    }
};

/// 示例：SystemVerilog 的 `is_type_name`。
/// 办法：在解析前对全部 token 做一次便宜的预扫描，收集 `typedef ... NAME ;` 里的 NAME
/// （以及 `parameter type NAME`）。这是一个只读集合，所以钩子是纯函数。
/// 局限：看不到 `import pkg::*` 带进来的类型；那种情况交给语义层的名字解析裁决（见设计文档 §6）。
pub const TypeNamePrescan = struct {
    names: std.StringHashMapUnmanaged(void) = .empty,

    pub fn isTypeName(self: *const TypeNamePrescan, name: []const u8) bool {
        return self.names.contains(name);
    }
};
