//! zhdl-parse：用一份 .gram 文法解析一个源文件，打印诊断与 CST，并做无损往返检查。
//!
//!   zhdl-parse [选项] <grammar.gram> <input>
//!     --no-dump        不打印 CST
//!     --sv-type-prescan  启用 SV 的 typedef 预扫描钩子（is_type_name）
//!     --stats          打印 token 数、事件数、memo 命中等统计
//!
//! 文法在运行时编译（解释器模式），所以改 .gram 不需要重新编译本程序。
//! 退出码：0 = 解析成功且无诊断且往返一致；1 = 有错误。

const std = @import("std");
const zhdl = @import("zhdl");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);

    var out_buf: [64 * 1024]u8 = undefined;
    var out_fw: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_fw.interface;
    var err_buf: [4096]u8 = undefined;
    var err_fw: std.Io.File.Writer = .init(.stderr(), io, &err_buf);
    const errw = &err_fw.interface;

    var dump = true;
    var prescan = false;
    var stats = false;
    var paths: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--no-dump")) dump = false else if (std.mem.eql(u8, arg, "--sv-type-prescan")) prescan = true else if (std.mem.eql(u8, arg, "--stats")) stats = true else if (std.mem.startsWith(u8, arg, "--")) {
            try errw.print("unknown option {s}\n", .{arg});
            try errw.flush();
            std.process.exit(2);
        } else try paths.append(a, arg);
    }
    if (paths.items.len != 2) {
        try errw.writeAll("usage: zhdl-parse [--no-dump] [--sv-type-prescan] [--stats] <grammar.gram> <input>\n");
        try errw.flush();
        std.process.exit(2);
    }
    const gram_path = paths.items[0];
    const in_path = paths.items[1];

    const cwd = std.Io.Dir.cwd();
    const gram_src = cwd.readFileAlloc(io, gram_path, a, .limited(16 << 20)) catch |e| {
        try errw.print("cannot read {s}: {s}\n", .{ gram_path, @errorName(e) });
        try errw.flush();
        std.process.exit(1);
    };
    const src = cwd.readFileAlloc(io, in_path, a, .limited(256 << 20)) catch |e| {
        try errw.print("cannot read {s}: {s}\n", .{ in_path, @errorName(e) });
        try errw.flush();
        std.process.exit(1);
    };

    // 1. 编译文法
    var gd: zhdl.gramc.Diag = .{};
    const g = zhdl.gramc.compile(a, gram_src, &gd) catch |e| switch (e) {
        error.GrammarError => {
            try errw.print("{s}:{d}:{d}: grammar error: {s}\n", .{ gram_path, gd.line, gd.col, gd.msg });
            try errw.flush();
            std.process.exit(1);
        },
        else => return e,
    };

    // 2. 词法 + （可选）钩子预扫描 + 解析
    const lx = try zhdl.lexer.lex(a, &g, src);
    var opts: zhdl.engine.Options = .{};
    var pre: zhdl.sv_hooks.TypeNamePrescan = undefined;
    if (prescan) {
        pre = try zhdl.sv_hooks.TypeNamePrescan.init(a, &g, src, lx);
        opts.hooks = pre.hooksFor();
    }
    const res = try zhdl.engine.parseTokens(a, &g, src, lx, opts);

    // 3. 诊断
    for (res.diagnostics) |d| {
        const lc = zhdl.lexer.lineCol(src, d.offset);
        try errw.print("{s}:{d}:{d}: error: {s}\n", .{ in_path, lc.line, lc.col, d.message });
        try printCaret(errw, src, d.offset, lc.col);
    }
    try errw.flush();

    var failed = res.diagnostics.len > 0;
    if (res.cst) |c| {
        if (dump) try c.dump(out);
        const same = try c.roundTrip(a);
        try out.print("round-trip: {s} ({d} bytes, {d} tokens, {d} CST nodes)\n", .{ if (same) "OK" else "MISMATCH", src.len, res.lex.tokens.len, c.nodes.len });
        if (!same) failed = true;
    } else {
        try out.writeAll("no CST (parse failed)\n");
        failed = true;
    }
    if (stats) try out.print("stats: {d} events, {d} memo entries, {d} memo hits\n", .{ res.stats.events, res.stats.memo_entries, res.stats.memo_hits });
    try out.flush();
    if (failed) std.process.exit(1);
}

fn printCaret(w: *std.Io.Writer, src: []const u8, off: u32, col: u32) !void {
    var s: usize = off;
    while (s > 0 and src[s - 1] != '\n') s -= 1;
    var e: usize = off;
    while (e < src.len and src[e] != '\n') e += 1;
    try w.print("    {s}\n    ", .{src[s..e]});
    for (1..col) |i| try w.writeByte(if (src[s + i - 1] == '\t') '\t' else ' ');
    try w.writeAll("^\n");
}
