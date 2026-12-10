//! frontend.zig — Wires the layers together: preprocess → lex → (optional hook prescan) → parse → CST,
//! and maps diagnostics back to original file locations (including the macro-expansion chain). The CLI, corpus tests, and benchmarks all go through here.

const std = @import("std");
const ir = @import("ir.zig");
const lexer = @import("lexer.zig");
const engine = @import("engine.zig");
const preproc = @import("preproc.zig");
const sv_hooks = @import("sv_hooks.zig");

/// Loader for the real filesystem (needs std.Io).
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
    /// Enable the SV typedef prescan (the is_type_name hook)
    sv_type_prescan: bool = false,
};

pub const Unit = struct {
    pp: *preproc.Preprocessor,
    text: preproc.Output,
    result: engine.ParseResult,

    /// Origin of each token (file id, offset within the file, innermost macro expansion). Indices match result.lex.tokens.
    pub fn tokenOrigins(u: Unit, a: std.mem.Allocator) ![]preproc.Origin {
        const toks = u.result.lex.tokens;
        const out = try a.alloc(preproc.Origin, toks.len);
        for (toks, 0..) |t, i| out[i] = u.text.origin(t.start);
        return out;
    }

    /// Lossless parse: CST text == preprocessor output, and the preprocessor record fully covers every original file.
    pub fn roundTrip(u: Unit, a: std.mem.Allocator) !bool {
        const c = u.result.cst orelse return false;
        return (try c.roundTrip(a)) and u.pp.checkCoverage();
    }
};

/// Preprocess and parse a top-level file. The preprocessor pp can be reused across files (macros are shared within a compilation unit).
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

/// Print one diagnostic: "file:line:col: error: msg", the source line with a caret, and the macro-expansion chain.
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

/// Print every diagnostic for a compilation unit (preprocessor diagnostics are printed separately by the caller via pp.diags).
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

// ───────────────────────── Differential comparison ─────────────────────────

/// Compare two parse results and return a description of the first difference (null = identical).
/// Used by interpreter-vs-generated-parser differential tests: the token stream, diagnostics, CST nodes/children/fields, and statistics must all match.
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
