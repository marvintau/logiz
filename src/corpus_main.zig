//! zhdl-corpus: run the regression corpus in tests/corpus/manifest.txt.
//!
//!   zhdl-corpus <grammar.gram> <corpus_dir> [-v | -q | --bench N]
//!     -v        print the first diagnostic for every job
//!     -q        print only jobs that disagree with the expected result, plus the summary (used by zig build test)
//!     --bench N do not check, only time: run lex+parse N rounds per job, interpreter vs generated parser
//!
//! Differential test: every job is also run with the comptime-generated parser (the sv_parser module). The token stream,
//! CST (nodes, children, fields), and diagnostics (location + text) must match the interpreter exactly; any difference fails the job.
//!
//! Each job: create a preprocessor → preprocess → lex → parse → round-trip check (CST text == preprocessed output,
//! and the preprocessor's record covers every original file completely), then compare with the manifest expectation (pass / fail:<tok>).
//! If any job disagrees with its expectation, the exit code is 1 (`zig build test` fails because of that).

const std = @import("std");
const zhdl = @import("zhdl");
const sv_parser = @import("sv_parser");

pub const Job = struct {
    design: []const u8,
    config: []const u8,
    /// null = expected to pass; otherwise = the first diagnostic is expected to contain "found '<tok>'"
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
        var tro = true; // Same as the CLI: on by default.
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
    ok: bool, // Matches the expectation.
    parsed_clean: bool, // No diagnostics, and the round trip matches.
    first_diag: []const u8,
    bytes: usize,
    tokens: usize,
    nodes: usize,
    unit: ?zhdl.frontend.Unit,
    /// Whether the generated parser and the interpreter agree completely (null = they agree).
    diff: ?[]const u8 = null,
};

/// Preprocess one job (does not parse).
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

    // Differential: the generated parser (its own lexer tables + its own parse code) must produce exactly the same result.
    const lx2 = try zhdl.lexer.lex(a, sv_parser.grammar, out.text);
    const res2 = try sv_parser.Parser.parseTokens(a, out.text, lx2, .{});
    o.diff = try zhdl.frontend.diffResults(a, u.result, res2);
    if (job.expect_fail) |tok| {
        const needle = try std.fmt.allocPrint(a, "found '{s}'", .{tok});
        const first_line = o.first_diag[0 .. std.mem.indexOfScalar(u8, o.first_diag, '\n') orelse o.first_diag.len];
        // Expected failure: it did fail, for the expected reason, and the failure is still lossless (Error nodes keep the original text).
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
        // One arena per job, so memory does not grow with the size of the corpus.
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

    // Semantic layer (v1): lower+resolve every Ibex synth-pass compilation unit together.
    // Missing packages such as ibex_cheriot_pkg are soft diagnostics; other unresolved packages fail the run.
    const sem_ok = try runIbexSem(out, &g, fsl.loader(), jobs, quiet);
    try out.flush();
    if (n_ok != jobs.len or !sem_ok) std.process.exit(1);
}

/// Parse every Ibex `synth`/`pass` job into one arena, then `analyzeUnits`. Returns false on failure.
fn runIbexSem(
    out: *std.Io.Writer,
    g: *const zhdl.ir.Grammar,
    loader: zhdl.preproc.Loader,
    jobs: []const Job,
    quiet: bool,
) !bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const sa = arena.allocator();

    var csts: std.ArrayList(*const zhdl.cst.Cst) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (jobs) |job| {
        if (!std.mem.eql(u8, job.design, "ibex")) continue;
        if (!std.mem.eql(u8, job.config, "synth")) continue;
        if (job.expect_fail != null) continue;
        const pre = try preprocess(sa, loader, job);
        const text = pre.out orelse {
            try out.print("ibex-sem: cannot preprocess {s}\n", .{job.file});
            return false;
        };
        const u = try zhdl.frontend.parseOutput(sa, g, pre.pp, text, .{});
        if (u.result.diagnostics.len != 0 or u.result.cst == null) {
            try out.print("ibex-sem: parse failed for {s}\n", .{std.fs.path.basename(job.file)});
            return false;
        }
        const held = try sa.create(zhdl.engine.ParseResult);
        held.* = u.result;
        const cptr: *const zhdl.cst.Cst = if (held.cst) |*c| c else unreachable;
        try csts.append(sa, cptr);
        try names.append(sa, std.fs.path.basename(job.file));
    }
    if (csts.items.len == 0) {
        try out.writeAll("ibex-sem: no Ibex synth-pass jobs\n");
        return false;
    }

    const an = try zhdl.sem.analyzeUnits(sa, csts.items);

    // Soft: only ibex_cheriot_pkg (absent from the corpus) may be a missing package.
    for (an.diags) |d| {
        if (d.kind != .unresolved_package) continue;
        if (std.mem.indexOf(u8, d.message, "ibex_cheriot_pkg") != null) continue;
        try out.print("ibex-sem: unexpected unresolved package: {s}\n", .{d.message});
        return false;
    }

    // Every synth-pass file must contribute a package or module symbol whose name matches the stem.
    for (names.items) |base| {
        const stem = if (std.mem.endsWith(u8, base, ".sv")) base[0 .. base.len - 3] else base;
        var found = false;
        for (an.units) |*u| {
            if (u.findSymbol(stem, .package) != null or u.findSymbol(stem, .module) != null) {
                found = true;
                break;
            }
        }
        if (!found) {
            try out.print("ibex-sem: missing design unit for {s}\n", .{base});
            return false;
        }
    }

    // Files that do not mention cheriot must fully resolve (with ibex_pkg in the library).
    for (an.units, 0..) |*u, i| {
        const base = names.items[i];
        const src = csts.items[i].src;
        if (std.mem.indexOf(u8, src, "ibex_cheriot_pkg") != null) continue;
        const n = zhdl.sem.unresolvedCount(u);
        if (n != 0) {
            try out.print("ibex-sem: {s}: {d} unresolved name(s) after resolve\n", .{ base, n });
            return false;
        }
    }

    if (!quiet) {
        try out.print("ibex-sem: {d} units lowered and resolved (cheriot package absences allowed)\n", .{csts.items.len});
    } else {
        try out.print("ibex-sem: {d}/{d} Ibex synth units OK\n", .{ csts.items.len, csts.items.len });
    }
    return true;
}

// ───────────────────────── Benchmark ─────────────────────────

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).toNanoseconds();
}

/// Each job: preprocess once (timed separately), then run lex+parse n rounds and keep the fastest (to cut noise).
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
        // Aggregate by design.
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
