//! frontend.zig — 把各层串起来：预处理 → 词法 → （可选钩子预扫描）→ 解析 → CST，
//! 并负责把诊断映射回原始文件位置（含宏展开链）。CLI、语料测试、基准都走这里。

const std = @import("std");
const ir = @import("ir.zig");
const lexer = @import("lexer.zig");
const engine = @import("engine.zig");
const preproc = @import("preproc.zig");
const sv_hooks = @import("sv_hooks.zig");

/// 真实文件系统的 Loader（需要 std.Io）。
pub const FsLoader = struct {
    io: std.Io,
    fn read(ctx: ?*anyopaque, a: std.mem.Allocator, path: []const u8) ?[]const u8 {
        const self: *const FsLoader = @ptrCast(@alignCast(ctx.?));
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(256 << 20)) catch null;
    }
    pub fn loader(self: *const FsLoader) preproc.Loader {
        return .{ .ctx = @constCast(self), .read = read };
    }
};

pub const Options = struct {
    /// 启用 SV typedef 预扫描（is_type_name 钩子）
    sv_type_prescan: bool = false,
};

pub const Unit = struct {
    pp: *preproc.Preprocessor,
    text: preproc.Output,
    result: engine.ParseResult,

    /// 每个 token 的来源（文件 id、文件内偏移、最内层宏展开）。下标与 result.lex.tokens 一致。
    pub fn tokenOrigins(u: Unit, a: std.mem.Allocator) ![]preproc.Origin {
        const toks = u.result.lex.tokens;
        const out = try a.alloc(preproc.Origin, toks.len);
        for (toks, 0..) |t, i| out[i] = u.text.origin(t.start);
        return out;
    }

    /// 解析无损：CST 文本 == 预处理输出，且预处理记录完整覆盖了每个原始文件。
    pub fn roundTrip(u: Unit, a: std.mem.Allocator) !bool {
        const c = u.result.cst orelse return false;
        return (try c.roundTrip(a)) and u.pp.checkCoverage();
    }
};

/// 预处理并解析一个顶层文件。预处理器 pp 可以跨文件复用（宏在编译单元内共享）。
pub fn parseFile(a: std.mem.Allocator, g: *const ir.Grammar, pp: *preproc.Preprocessor, path: []const u8, opts: Options) !?Unit {
    const out = (try pp.processFile(path)) orelse return null;
    return try parseOutput(a, g, pp, out, opts);
}

pub fn parseOutput(a: std.mem.Allocator, g: *const ir.Grammar, pp: *preproc.Preprocessor, out: preproc.Output, opts: Options) !Unit {
    const lx = try lexer.lex(a, g, out.text);
    var eo: engine.Options = .{};
    if (opts.sv_type_prescan) {
        const pre = try a.create(sv_hooks.TypeNamePrescan);
        pre.* = try sv_hooks.TypeNamePrescan.init(a, g, out.text, lx);
        eo.hooks = pre.hooksFor();
    }
    const res = try engine.parseTokens(a, g, out.text, lx, eo);
    return .{ .pp = pp, .text = out, .result = res };
}

/// 打印一条诊断："file:line:col: error: msg"、原始行与插入符、宏展开链。
pub fn writeDiag(w: *std.Io.Writer, pp: *const preproc.Preprocessor, at: preproc.TextRef, message: []const u8) !void {
    try pp.writeLocation(w, at);
    try w.print(": error: {s}\n", .{message});
    if (at.buf != preproc.no_buf) {
        const o = pp.originOf(at);
        const f = pp.files.items[o.file];
        const lc = f.lineCol(o.offset);
        try printCaret(w, f.text, o.offset, lc.col);
        try pp.writeExpansionChain(w, at);
    }
}

/// 打印一个编译单元的全部诊断（预处理诊断由调用方单独打印 pp.diags）。
pub fn writeParseDiags(w: *std.Io.Writer, u: Unit) !void {
    for (u.result.diagnostics) |d| try writeDiag(w, u.pp, u.text.locate(d.offset), d.message);
}

pub fn printCaret(w: *std.Io.Writer, src: []const u8, off: u32, col: u32) !void {
    var s: usize = @min(off, src.len);
    while (s > 0 and src[s - 1] != '\n') s -= 1;
    var e: usize = @min(off, src.len);
    while (e < src.len and src[e] != '\n') e += 1;
    try w.print("    {s}\n    ", .{src[s..e]});
    for (1..col) |i| try w.writeByte(if (s + i - 1 < src.len and src[s + i - 1] == '\t') '\t' else ' ');
    try w.writeAll("^\n");
}

// ───────────────────────── 差分比较 ─────────────────────────

/// 比较两个解析结果，返回第一处差异的描述（null = 完全相同）。
/// 用于解释器 vs 生成的解析器的差分测试：token 流、诊断、CST 节点/子节点/字段、统计都要相同。
pub fn diffResults(a: std.mem.Allocator, x: engine.ParseResult, y: engine.ParseResult) !?[]const u8 {
    if (x.lex.tokens.len != y.lex.tokens.len) return "token count differs";
    for (x.lex.tokens, y.lex.tokens, 0..) |t, u, i| if (!std.meta.eql(t, u))
        return try std.fmt.allocPrint(a, "token {d} differs", .{i});
    if (x.diagnostics.len != y.diagnostics.len)
        return try std.fmt.allocPrint(a, "diagnostic count differs ({d} vs {d})", .{ x.diagnostics.len, y.diagnostics.len });
    for (x.diagnostics, y.diagnostics, 0..) |d, e, i| if (d.offset != e.offset or !std.mem.eql(u8, d.message, e.message))
        return try std.fmt.allocPrint(a, "diagnostic {d} differs: '{s}' vs '{s}'", .{ i, d.message, e.message });
    if ((x.cst == null) != (y.cst == null)) return "one CST is null";
    if (x.cst) |c| {
        const d = y.cst.?;
        if (c.root != d.root) return "root differs";
        if (c.nodes.len != d.nodes.len) return try std.fmt.allocPrint(a, "node count differs ({d} vs {d})", .{ c.nodes.len, d.nodes.len });
        for (c.nodes, d.nodes, 0..) |n, m, i| if (!std.meta.eql(n, m))
            return try std.fmt.allocPrint(a, "node {d} differs ({s} vs {s})", .{ i, c.kindName(@intCast(i)), d.kindName(@intCast(i)) });
        if (c.children.len != d.children.len) return "child count differs";
        for (c.children, d.children, 0..) |n, m, i| if (!std.meta.eql(n, m))
            return try std.fmt.allocPrint(a, "child {d} differs", .{i});
    }
    if (x.stats.events != y.stats.events or x.stats.memo_hits != y.stats.memo_hits or x.stats.memo_entries != y.stats.memo_entries)
        return "parser statistics differ";
    return null;
}
