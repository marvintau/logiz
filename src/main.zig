//! zhdl-parse: preprocess and parse one or more source files, print diagnostics and the CST, and check a lossless round trip.
//!
//!   zhdl-parse [options] <grammar.gram> <input>...
//!   zhdl-parse --generated [options] <input>...  use the SV parser generated at build time (does not read a .gram)
//!     -I<dir> / -I <dir>  `include search directory (repeatable)
//!     -D<NAME>[=<VAL>]    predefined macro (repeatable)
//!     -E                  preprocess only: print the expanded text to stdout
//!     --no-translate-off  do not skip code between // pragma translate_off … translate_on
//!                         (skipped by default, matching synthesis tools; --translate-off is still accepted and means the default)
//!     --no-pp             do not run the preprocessor (` directives in the input become lexer errors)
//!     --no-dump           do not print the CST
//!     --sv-type-prescan   enable the SV typedef prescan hook (is_type_name)
//!     --generated         use the comptime-generated parser (grammars/sv_subset.gram, compiled in at build time)
//!     --stats             print token count, event count, memo hits, and related stats
//!
//! Multiple input files are processed in order and share macro definitions (one compilation unit), matching common simulator behavior.
//! The grammar is compiled at runtime (interpreter mode), so editing a .gram does not require rebuilding this program.
//! Exit code: 0 = everything succeeded, with no diagnostics and a matching round trip; 1 = errors; 2 = usage error.

const std = @import("std");
const zhdl = @import("zhdl");
const sv_parser = @import("sv_parser");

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
    var only_pp = false;
    var no_pp = false;
    var translate_off = true;
    var generated = false;
    var paths: std.ArrayList([]const u8) = .empty;
    var incdirs: std.ArrayList([]const u8) = .empty;
    var defines: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const eql = std.mem.eql;
        if (eql(u8, arg, "--no-dump")) {
            dump = false;
        } else if (eql(u8, arg, "--sv-type-prescan")) {
            prescan = true;
        } else if (eql(u8, arg, "--stats")) {
            stats = true;
        } else if (eql(u8, arg, "-E")) {
            only_pp = true;
        } else if (eql(u8, arg, "--generated")) {
            generated = true;
        } else if (eql(u8, arg, "--translate-off")) {
            translate_off = true;
        } else if (eql(u8, arg, "--no-translate-off")) {
            translate_off = false;
        } else if (eql(u8, arg, "--no-pp")) {
            no_pp = true;
        } else if (std.mem.startsWith(u8, arg, "-I") or std.mem.startsWith(u8, arg, "-D")) {
            var v = arg[2..];
            if (v.len == 0) {
                i += 1;
                if (i >= args.len) usage(errw);
                v = args[i];
            }
            try (if (arg[1] == 'I') &incdirs else &defines).append(a, v);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try errw.print("unknown option {s}\n", .{arg});
            usage(errw);
        } else try paths.append(a, arg);
    }
    const cwd = std.Io.Dir.cwd();
    // 1. Grammar: with --generated, use the one compiled in; otherwise compile the .gram at runtime (interpreter).
    var g: zhdl.ir.Grammar = undefined;
    var inputs: []const []const u8 = undefined;
    if (generated) {
        if (paths.items.len < 1) usage(errw);
        g = sv_parser.grammar.*;
        inputs = paths.items;
    } else {
        if (paths.items.len < 2) usage(errw);
        const gram_path = paths.items[0];
        inputs = paths.items[1..];
        const gram_src = cwd.readFileAlloc(io, gram_path, a, .limited(16 << 20)) catch |e| {
            try errw.print("cannot read {s}: {s}\n", .{ gram_path, @errorName(e) });
            try errw.flush();
            std.process.exit(1);
        };
        var gd: zhdl.gramc.Diag = .{};
        g = zhdl.gramc.compile(a, gram_src, &gd) catch |e| switch (e) {
            error.GrammarError => {
                try errw.print("{s}:{d}:{d}: grammar error: {s}\n", .{ gram_path, gd.line, gd.col, gd.msg });
                try errw.flush();
                std.process.exit(1);
            },
            else => return e,
        };
    }

    // 2. Preprocessor (shared by every input)
    const fsl: zhdl.frontend.FsLoader = .{ .io = io };
    var pp = zhdl.preproc.Preprocessor.init(a, .{ .honor_translate_off = translate_off }, fsl.loader(), incdirs.items);
    for (defines.items) |d| try pp.defineFromCli(d);

    var failed = false;
    for (inputs) |in_path| {
        const n_pp_diags = pp.diags.items.len;
        var text: zhdl.preproc.Output = undefined;
        if (no_pp) {
            const src = cwd.readFileAlloc(io, in_path, a, .limited(256 << 20)) catch |e| {
                try errw.print("cannot read {s}: {s}\n", .{ in_path, @errorName(e) });
                failed = true;
                continue;
            };
            text = try pp.passthrough(in_path, src);
        } else {
            text = (try pp.processFile(in_path)) orelse {
                try errw.print("cannot read {s}\n", .{in_path});
                failed = true;
                continue;
            };
        }
        for (pp.diags.items[n_pp_diags..]) |d| try zhdl.frontend.writeDiag(errw, &pp, d.at, d.message);
        if (pp.diags.items.len > n_pp_diags) failed = true;
        if (only_pp) {
            try out.writeAll(text.text);
            continue;
        }

        // 3. Lex + parse + diagnostics
        const u = if (generated) blk: {
            // Generated parser: same flow as the interpreter, with the parse function swapped for the comptime-generated one.
            const lx = try zhdl.lexer.lex(a, sv_parser.grammar, text.text);
            var eo: zhdl.engine.Options = .{};
            if (prescan) {
                const pre = try a.create(zhdl.sv_hooks.TypeNamePrescan);
                pre.* = try zhdl.sv_hooks.TypeNamePrescan.init(a, sv_parser.grammar, text.text, lx);
                eo.hooks = pre.hooksFor();
            }
            const res = try sv_parser.Parser.parseTokens(a, text.text, lx, eo);
            break :blk zhdl.frontend.Unit{ .pp = &pp, .text = text, .result = res };
        } else try zhdl.frontend.parseOutput(a, &g, &pp, text, .{ .sv_type_prescan = prescan });
        try zhdl.frontend.writeParseDiags(errw, u);
        try errw.flush();
        if (u.result.diagnostics.len > 0) failed = true;

        if (u.result.cst) |c| {
            if (dump) try c.dump(out);
            const same = try u.roundTrip(a);
            try out.print("{s}: round-trip: {s} ({d} bytes after preprocessing, {d} tokens, {d} CST nodes)\n", .{ in_path, if (same) "OK" else "MISMATCH", text.text.len, u.result.lex.tokens.len, c.nodes.len });
            if (!same) failed = true;
        } else {
            try out.print("{s}: no CST (parse failed)\n", .{in_path});
            failed = true;
        }
        if (stats) try out.print("stats: {d} events, {d} memo entries, {d} memo hits\n", .{ u.result.stats.events, u.result.stats.memo_entries, u.result.stats.memo_hits });
    }
    if (stats and pp.recorded.items.len > 0) {
        try out.print("recorded directives: {d}\n", .{pp.recorded.items.len});
    }
    try out.flush();
    try errw.flush();
    if (failed) std.process.exit(1);
}

fn usage(errw: *std.Io.Writer) noreturn {
    errw.writeAll("usage: zhdl-parse [--generated] [-I dir] [-D NAME[=VAL]] [-E] [--no-translate-off] [--no-pp] [--no-dump] [--sv-type-prescan] [--stats] <grammar.gram> <input>...   (with --generated: no grammar argument)\n") catch {};
    errw.flush() catch {};
    std.process.exit(2);
}
