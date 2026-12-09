//! zhdl-corpus：跑 tests/corpus/manifest.txt 里的回归语料。
//!
//!   zhdl-corpus <grammar.gram> <corpus_dir> [-v | -q]
//!     -v  每个任务都打印第一条诊断    -q  只打印与预期不符的任务和汇总（zig build test 用）
//!
//! 每个任务：新建预处理器 → 预处理 → 词法 → 解析 → 往返检查（CST 文本 == 预处理输出，
//! 且预处理记录完整覆盖每个原始文件），然后与清单里的预期（pass / fail:<tok>）对比。
//! 任何一个任务与预期不符，退出码为 1（`zig build test` 会因此失败）。

const std = @import("std");
const zhdl = @import("zhdl");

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
        var tro = false;
        while (it.next()) |fl| {
            if (std.mem.startsWith(u8, fl, "-I")) {
                try inc.append(a, try std.fs.path.join(a, &.{ dir, fl[2..] }));
            } else if (std.mem.startsWith(u8, fl, "-D")) {
                try defs.append(a, fl[2..]);
            } else if (std.mem.eql(u8, fl, "--translate-off")) {
                tro = true;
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
    if (job.expect_fail) |tok| {
        const needle = try std.fmt.allocPrint(a, "found '{s}'", .{tok});
        const first_line = o.first_diag[0 .. std.mem.indexOfScalar(u8, o.first_diag, '\n') orelse o.first_diag.len];
        // 预期失败：确实失败、原因对得上，而且就算失败也必须是无损的（Error 节点保留原文）
        o.ok = !o.parsed_clean and std.mem.indexOf(u8, first_line, needle) != null and
            (if (u.result.cst) |c| try c.roundTrip(a) else false);
    } else o.ok = o.parsed_clean;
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

    var n_ok: usize = 0;
    var n_pass: usize = 0;
    var total_bytes: usize = 0;
    for (jobs) |job| {
        // 每个任务一个 arena，避免语料越大内存越涨
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const o = try runJob(arena.allocator(), &g, fsl.loader(), job);
        if (o.ok) n_ok += 1;
        if (o.parsed_clean) n_pass += 1;
        total_bytes += o.bytes;
        const status = if (o.parsed_clean) "PASS" else "FAIL";
        const verdict = if (o.ok) (if (job.expect_fail != null) "expected" else "") else "UNEXPECTED";
        if (quiet and o.ok) continue;
        try out.print("{s:<13} {s:<7} {s:<4} {s:<10} {s:<40} {d:>7} B {d:>6} tok {d:>6} nodes\n", .{ job.design, job.config, status, verdict, std.fs.path.basename(job.file), o.bytes, o.tokens, o.nodes });
        if ((!o.ok or verbose) and o.first_diag.len > 0) {
            var lines = std.mem.splitScalar(u8, o.first_diag, '\n');
            while (lines.next()) |l| if (l.len > 0) try out.print("      {s}\n", .{l});
        }
    }
    try out.print("\ncorpus: {d} jobs, {d} parse clean, {d} fail as expected, {d} unexpected; {d} bytes after preprocessing\n", .{ jobs.len, n_pass, n_ok - n_pass, jobs.len - n_ok, total_bytes });
    try out.flush();
    if (n_ok != jobs.len) std.process.exit(1);
}
