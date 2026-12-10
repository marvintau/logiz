//! zhdl-corpus：跑 tests/corpus/manifest.txt 里的回归语料。
//!
//!   zhdl-corpus <grammar.gram> <corpus_dir> [-v | -q | --bench N]
//!     -v        每个任务都打印第一条诊断
//!     -q        只打印与预期不符的任务和汇总（zig build test 用）
//!     --bench N 不做检查，只计时：每个任务的 词法+解析 跑 N 轮，解释器 vs 生成的解析器
//!
//! 差分测试：每个任务都再用 comptime 生成的解析器（sv_parser 模块）跑一遍，要求 token 流、
//! CST（节点、子节点、字段）、诊断（位置 + 文本）与解释器完全相同；不同就算这个任务失败。
//!
//! 每个任务：新建预处理器 → 预处理 → 词法 → 解析 → 往返检查（CST 文本 == 预处理输出，
//! 且预处理记录完整覆盖每个原始文件），然后与清单里的预期（pass / fail:<tok>）对比。
//! 任何一个任务与预期不符，退出码为 1（`zig build test` 会因此失败）。

const std = @import("std");
const zhdl = @import("zhdl");
const sv_parser = @import("sv_parser");

pub const Job = struct {
    design: []const u8,
    config: []const u8,
    /// null = 预期通过；否则 = 预期第一条诊断里含 "found '<tok>'"
    expect_fail: ?[]const u8,
    file: []const u8,
    incdirs: []const []const u8,
    defines: []const []const u8,
    translate_off: bool,
};

pub fn parseManifest(a: std.mem.Allocator, dir: []const u8, text: []const u8) ![]Job {
    var jobs: std.ArrayList(Job) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const l = std.mem.trim(u8, line, " \t\r");
        if (l.len == 0 or l[0] == '#') continue;
        var it = std.mem.tokenizeAny(u8, l, " \t");
        const design = it.next() orelse continue;
        const config = it.next() orelse return error.BadManifest;
        const expect = it.next() orelse return error.BadManifest;
        const file = it.next() orelse return error.BadManifest;
        var inc: std.ArrayList([]const u8) = .empty;
        var defs: std.ArrayList([]const u8) = .empty;
        var tro = true; // 与 CLI 一致：默认打开
        while (it.next()) |fl| {
            if (std.mem.startsWith(u8, fl, "-I")) {
                try inc.append(a, try std.fs.path.join(a, &.{ dir, fl[2..] }));
            } else if (std.mem.startsWith(u8, fl, "-D")) {
                try defs.append(a, fl[2..]);
            } else if (std.mem.eql(u8, fl, "--no-translate-off")) {
                tro = false;
            } else return error.BadManifest;
        }
        try jobs.append(a, .{
            .design = design,
            .config = config,
            .expect_fail = if (std.mem.startsWith(u8, expect, "fail:")) expect[5..] else null,
            .file = try std.fs.path.join(a, &.{ dir, file }),
            .incdirs = inc.items,
            .defines = defs.items,
            .translate_off = tro,
        });
    }
    return jobs.items;
}

pub const Outcome = struct {
    ok: bool, // 与预期一致
    parsed_clean: bool, // 无诊断 + 往返一致
    first_diag: []const u8,
    bytes: usize,
    tokens: usize,
    nodes: usize,
    unit: ?zhdl.frontend.Unit,
    /// 生成的解析器与解释器的结果是否完全一致（null = 一致）
    diff: ?[]const u8 = null,
};

/// 预处理一个任务（不解析）。
pub fn preprocess(a: std.mem.Allocator, loader: zhdl.preproc.Loader, job: Job) !struct { pp: *zhdl.preproc.Preprocessor, out: ?zhdl.preproc.Output } {
    const pp = try a.create(zhdl.preproc.Preprocessor);
    pp.* = zhdl.preproc.Preprocessor.init(a, .{ .honor_translate_off = job.translate_off }, loader, job.incdirs);
    for (job.defines) |d| try pp.defineFromCli(d);
    return .{ .pp = pp, .out = try pp.processFile(job.file) };
}

pub fn runJob(a: std.mem.Allocator, g: *const zhdl.ir.Grammar, loader: zhdl.preproc.Loader, job: Job) !Outcome {
    const pre = try preprocess(a, loader, job);
    var o: Outcome = .{ .ok = false, .parsed_clean = false, .first_diag = "", .bytes = 0, .tokens = 0, .nodes = 0, .unit = null };
    const out = pre.out orelse {
        o.first_diag = "cannot read file";
        return o;
    };
    const u = try zhdl.frontend.parseOutput(a, g, pre.pp, out, .{});
    o.unit = u;
    o.bytes = out.text.len;
    o.tokens = u.result.lex.tokens.len;
    if (u.result.cst) |c| o.nodes = c.nodes.len;
    const n_diags = pre.pp.diags.items.len + u.result.diagnostics.len;
    if (n_diags > 0) {
        var w: std.Io.Writer.Allocating = .init(a);
        if (pre.pp.diags.items.len > 0) {
            const d = pre.pp.diags.items[0];
            try zhdl.frontend.writeDiag(&w.writer, pre.pp, d.at, d.message);
        } else {
            const d = u.result.diagnostics[0];
            try zhdl.frontend.writeDiag(&w.writer, pre.pp, out.locate(d.offset), d.message);
        }
        o.first_diag = w.written();
    }
    o.parsed_clean = n_diags == 0 and try u.roundTrip(a);

    // 差分：生成的解析器（自己的词法表 + 自己的解析代码）必须给出完全相同的结果
    const lx2 = try zhdl.lexer.lex(a, sv_parser.grammar, out.text);
    const res2 = try sv_parser.Parser.parseTokens(a, out.text, lx2, .{});
    o.diff = try zhdl.frontend.diffResults(a, u.result, res2);
    if (job.expect_fail) |tok| {
        const needle = try std.fmt.allocPrint(a, "found '{s}'", .{tok});
        const first_line = o.first_diag[0 .. std.mem.indexOfScalar(u8, o.first_diag, '\n') orelse o.first_diag.len];
        // 预期失败：确实失败、原因对得上，而且就算失败也必须是无损的（Error 节点保留原文）
        o.ok = !o.parsed_clean and std.mem.indexOf(u8, first_line, needle) != null and
            (if (u.result.cst) |c| try c.roundTrip(a) else false);
    } else o.ok = o.parsed_clean;
    if (o.diff != null) o.ok = false;
    return o;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var out_buf: [64 * 1024]u8 = undefined;
    var out_fw: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_fw.interface;

    if (args.len < 3) {
        try out.writeAll("usage: zhdl-corpus <grammar.gram> <corpus_dir> [-v]\n");
        try out.flush();
        std.process.exit(2);
    }
    const verbose = args.len > 3 and std.mem.eql(u8, args[3], "-v");
    const bench_rounds: ?u32 = if (args.len > 4 and std.mem.eql(u8, args[3], "--bench")) try std.fmt.parseInt(u32, args[4], 10) else null;
    const quiet = args.len > 3 and std.mem.eql(u8, args[3], "-q");
    const cwd = std.Io.Dir.cwd();
    const gram_src = try cwd.readFileAlloc(io, args[1], a, .limited(16 << 20));
    var gd: zhdl.gramc.Diag = .{};
    const g = zhdl.gramc.compile(a, gram_src, &gd) catch |e| {
        try out.print("{s}:{d}:{d}: grammar error: {s}\n", .{ args[1], gd.line, gd.col, gd.msg });
        try out.flush();
        return e;
    };
    const manifest_path = try std.fs.path.join(a, &.{ args[2], "manifest.txt" });
    const manifest = try cwd.readFileAlloc(io, manifest_path, a, .limited(1 << 20));
    const jobs = try parseManifest(a, args[2], manifest);
    const fsl: zhdl.frontend.FsLoader = .{ .io = io };

    if (bench_rounds) |n| return bench(a, io, out, &g, fsl.loader(), jobs, n);

    var n_ok: usize = 0;
    var n_pass: usize = 0;
    var n_diff: usize = 0;
    var total_bytes: usize = 0;
    for (jobs) |job| {
        // 每个任务一个 arena，避免语料越大内存越涨
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const o = try runJob(arena.allocator(), &g, fsl.loader(), job);
        if (o.ok) n_ok += 1;
        if (o.parsed_clean) n_pass += 1;
        if (o.diff != null) n_diff += 1;
        total_bytes += o.bytes;
        const status = if (o.parsed_clean) "PASS" else "FAIL";
        const verdict = if (o.diff != null) "GEN-DIFF" else if (o.ok) (if (job.expect_fail != null) "expected" else "") else "UNEXPECTED";
        if (quiet and o.ok) continue;
        try out.print("{s:<13} {s:<7} {s:<4} {s:<10} {s:<40} {d:>7} B {d:>6} tok {d:>6} nodes\n", .{ job.design, job.config, status, verdict, std.fs.path.basename(job.file), o.bytes, o.tokens, o.nodes });
        if (o.diff) |d| try out.print("      generated parser differs from interpreter: {s}\n", .{d});
        if ((!o.ok or verbose) and o.first_diag.len > 0) {
            var lines = std.mem.splitScalar(u8, o.first_diag, '\n');
            while (lines.next()) |l| if (l.len > 0) try out.print("      {s}\n", .{l});
        }
    }
    try out.print("\ncorpus: {d} jobs, {d} parse clean, {d} fail as expected, {d} unexpected; {d} bytes after preprocessing\n", .{ jobs.len, n_pass, n_ok - n_pass, jobs.len - n_ok, total_bytes });
    try out.print("differential (interpreter vs generated): {d}/{d} identical\n", .{ jobs.len - n_diff, jobs.len });
    try out.flush();
    if (n_ok != jobs.len) std.process.exit(1);
}

// ───────────────────────── 基准 ─────────────────────────

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).toNanoseconds();
}

/// 每个任务：预处理一次（单独计时），然后 词法+解析 各跑 n 轮，取最快的一轮（减少噪声）。
fn bench(a: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, g: *const zhdl.ir.Grammar, loader: zhdl.preproc.Loader, jobs: []const Job, n: u32) !void {
    const Row = struct { design: []const u8, bytes: usize = 0, pp: i96 = 0, lex: i96 = 0, interp: i96 = 0, gen: i96 = 0 };
    var rows: std.ArrayList(Row) = .empty;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const sa = scratch.allocator();

    for (jobs) |job| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const ja = arena.allocator();
        const t0 = nowNs(io);
        const pre = try preprocess(ja, loader, job);
        const t_pp = nowNs(io) - t0;
        const text = (pre.out orelse continue).text;

        var best_lex: i96 = std.math.maxInt(i96);
        var best_interp: i96 = std.math.maxInt(i96);
        var best_gen: i96 = std.math.maxInt(i96);
        for (0..n) |_| {
            _ = scratch.reset(.retain_capacity);
            var t = nowNs(io);
            const lx = try zhdl.lexer.lex(sa, g, text);
            best_lex = @min(best_lex, nowNs(io) - t);

            _ = scratch.reset(.retain_capacity);
            t = nowNs(io);
            const lx1 = try zhdl.lexer.lex(sa, g, text);
            const r1 = try zhdl.engine.parseTokens(sa, g, text, lx1, .{});
            std.mem.doNotOptimizeAway(r1.diagnostics.len);
            best_interp = @min(best_interp, nowNs(io) - t);

            _ = scratch.reset(.retain_capacity);
            t = nowNs(io);
            const lx2 = try zhdl.lexer.lex(sa, sv_parser.grammar, text);
            const r2 = try sv_parser.Parser.parseTokens(sa, text, lx2, .{});
            std.mem.doNotOptimizeAway(r2.diagnostics.len);
            best_gen = @min(best_gen, nowNs(io) - t);
            std.mem.doNotOptimizeAway(lx.tokens.len);
        }
        // 按 design 汇总
        const row = for (rows.items) |*r| {
            if (std.mem.eql(u8, r.design, job.design)) break r;
        } else blk: {
            try rows.append(a, .{ .design = job.design });
            break :blk &rows.items[rows.items.len - 1];
        };
        row.bytes += text.len;
        row.pp += t_pp;
        row.lex += best_lex;
        row.interp += best_interp;
        row.gen += best_gen;
    }

    try out.print("benchmark: {d} jobs, best of {d} rounds each (lex+parse; preprocessing timed once)\n\n", .{ jobs.len, n });
    try out.print("{s:<13} {s:>9} {s:>9} {s:>9} {s:>12} {s:>12} {s:>8}\n", .{ "design", "KiB", "pp ms", "lex ms", "interp ms", "generated ms", "speedup" });
    var tot: Row = .{ .design = "TOTAL" };
    for (rows.items) |r| {
        try printRow(out, r.design, r.bytes, r.pp, r.lex, r.interp, r.gen);
        tot.bytes += r.bytes;
        tot.pp += r.pp;
        tot.lex += r.lex;
        tot.interp += r.interp;
        tot.gen += r.gen;
    }
    try printRow(out, "TOTAL", tot.bytes, tot.pp, tot.lex, tot.interp, tot.gen);
    const mb = @as(f64, @floatFromInt(tot.bytes)) / (1024.0 * 1024.0);
    try out.print("\nthroughput (lex+parse): interpreter {d:.1} MiB/s, generated {d:.1} MiB/s; lexer alone {d:.1} MiB/s\n", .{
        mb / secs(tot.interp), mb / secs(tot.gen), mb / secs(tot.lex),
    });
    try out.flush();
}

fn secs(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e9;
}

fn printRow(out: *std.Io.Writer, name: []const u8, bytes: usize, pp: i96, lex: i96, interp: i96, gen: i96) !void {
    try out.print("{s:<13} {d:>9.0} {d:>9.2} {d:>9.2} {d:>12.2} {d:>12.2} {d:>7.2}x\n", .{
        name,
        @as(f64, @floatFromInt(bytes)) / 1024.0,
        secs(pp) * 1e3,
        secs(lex) * 1e3,
        secs(interp) * 1e3,
        secs(gen) * 1e3,
        secs(interp) / secs(gen),
    });
}
