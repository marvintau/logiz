//! host_hooks.zig — sketch of the semantic-predicate hook interface (v0.1)
//!
//! The grammar writes `&{ is_type_name(peek) }`, and when the parse engine reaches that point
//! it calls a function supplied by the host.
//! The engine itself knows nothing about SystemVerilog. Hooks are the only way
//! language-specific knowledge enters the engine.
//!
//! Three rules (so that PEG backtracking and memoization stay correct):
//!   1. Pure functions: the return value may depend only on (token position, the immutable
//!      snapshot held by the host). It must not change merely because the hook was called again.
//!   2. A hook must not modify parser state, and must not "write into the symbol table".
//!      When symbol information is needed, have the host prescan before parsing
//!      (see TypeNamePrescan below).
//!   3. A hook may only "look at" tokens; it must not consume input.

const std = @import("std");
const ir = @import("grammar_ir.zig");
const cst = @import("cst.zig");

/// The read-only view a hook sees.
pub const TokenView = struct {
    tokens: []const cst.Token,
    sources: []const []const u8,
    /// Current position (index of the first token not yet consumed).
    pos: u32,

    pub fn peek(self: TokenView, n: u32) ?cst.Token {
        const i = self.pos + n;
        return if (i < self.tokens.len) self.tokens[i] else null;
    }
    pub fn text(self: TokenView, t: cst.Token) []const u8 {
        return self.sources[@backingInt(t.file)][t.start..t.end];
    }
};

/// Calling convention from engine to host: function pointers (a vtable) rather than a comptime generic,
/// so the interpreter (at runtime) and a comptime-generated parser can share the same interface.
pub const HostHooks = struct {
    ctx: *anyopaque,
    /// hook: the hook id (declaration order inside hooks { } in the grammar); args: indices of the argument tokens, already resolved.
    call: *const fn (ctx: *anyopaque, hook: ir.HookId, view: TokenView, args: []const u32) bool,

    /// Default implementation, with no language knowledge at all: every hook returns false.
    pub const none: HostHooks = .{ .ctx = undefined, .call = alwaysFalse };

    fn alwaysFalse(_: *anyopaque, _: ir.HookId, _: TokenView, _: []const u32) bool {
        return false;
    }
};

/// Example: SystemVerilog's `is_type_name`.
/// Approach: before parsing, do one cheap prescan over every token and collect the NAME in
/// `typedef ... NAME ;` (and in `parameter type NAME`). The result is a read-only set, so the hook is pure.
/// Limitation: types brought in by `import pkg::*` are invisible; that case is left to name resolution
/// in the semantic layer (see design doc §6).
pub const TypeNamePrescan = struct {
    names: std.StringHashMapUnmanaged(void) = .empty,

    pub fn isTypeName(self: *const TypeNamePrescan, name: []const u8) bool {
        return self.names.contains(name);
    }
};
