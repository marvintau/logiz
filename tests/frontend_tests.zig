//! Frontend integration tests: parse SystemVerilog fragments with the real grammars/sv_subset.gram.
//! The grammar and the .sv sources are both embedded with @embedFile (see addAnonymousImport in build.zig).

const std = @import("std");
const zhdl = @import("zhdl");
const sv_parser = @import("sv_parser");
const Cst = zhdl.cst.Cst;

const gram_src = @embedFile("sv_subset.gram");
const counter_src = @embedFile("counter.sv");

/// One arena per test: all memory from grammar compilation and parsing is freed together.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    g: zhdl.ir.Grammar,

    fn init() !*Fixture {
        const f = try std.testing.allocator.create(Fixture);
        f.arena = .init(std.testing.allocator);
        var d: zhdl.gramc.Diag = .{};
        f.g = zhdl.gramc.compile(f.arena.allocator(), gram_src, &d) catch |e| {
            std.debug.print("grammar error {d}:{d}: {s}\n", .{ d.line, d.col, d.msg });
            return e;
        };
        return f;
    }
    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        std.testing.allocator.destroy(f);
    }
    fn parse(f: *Fixture, src: []const u8) !zhdl.engine.ParseResult {
        return zhdl.engine.parse(f.arena.allocator(), &f.g, src, .{});
    }
    /// Parse an expression: wrap it in `module m; assign x = <expr>; endmodule` and return the node on the right-hand side of the assign.
    fn expr(f: *Fixture, comptime e: []const u8) !struct { c: Cst, n: u32 } {
        const res = try f.parse("module m; assign x = " ++ e ++ "; endmodule\n");
        try expectNoDiags(res);
        const c = res.cst.?;
        const item = c.findKind(c.root, "AssignItem").?;
        return .{ .c = c, .n = c.childByField(item, "value").?.index };
    }
};

fn expectNoDiags(res: zhdl.engine.ParseResult) !void {
    for (res.diagnostics) |d| std.debug.print("unexpected diagnostic @{d}: {s}\n", .{ d.offset, d.message });
    try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
    try std.testing.expect(res.cst != null);
}

/// Print an expression subtree fully parenthesized, for example (a + (b * c)), in order to assert the shape of the tree.
fn sexpr(c: *const Cst, n: u32, w: *std.Io.Writer) !void {
    const k = c.kindName(n);
    const kids = c.kids(n);
    if (std.mem.eql(u8, k, "NameExpr") or std.mem.eql(u8, k, "NumberLit")) {
        for (kids, 0..) |ch, i| {
            if (i > 0) try w.writeAll("");
            if (ch.is_token) try w.writeAll(c.tokenText(ch.index));
        }
        return;
    }
    try w.writeAll("(");
    var first = true;
    for (kids) |ch| {
        if (!first) try w.writeAll(" ");
        first = false;
        if (ch.is_token) try w.writeAll(c.tokenText(ch.index)) else try sexpr(c, ch.index, w);
    }
    try w.writeAll(")");
}

fn expectShape(f: *Fixture, comptime e: []const u8, want: []const u8) !void {
    const r = try f.expr(e);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try sexpr(&r.c, r.n, &out.writer);
    std.testing.expectEqualStrings(want, out.written()) catch |err| {
        std.debug.print("expression: {s}\n", .{e});
        return err;
    };
}

// ───────────────────────── counter.sv ─────────────────────────

test "counter.sv parses without diagnostics and round-trips byte-for-byte" {
    const f = try Fixture.init();
    defer f.deinit();
    const res = try f.parse(counter_src);
    try expectNoDiags(res);
    const c = res.cst.?;
    try std.testing.expect(try c.roundTrip(f.arena.allocator()));

    // The root is SourceText. Inside it is one ModuleDecl, named counter.
    try std.testing.expectEqualStrings("SourceText", c.kindName(c.root));
    const m = c.findKind(c.root, "ModuleDecl").?;
    try std.testing.expectEqualStrings("counter", c.tokenText(c.childByField(m, "name").?.index));
    // Two parameter ports, and 8 ANSI ports.
    var n_ports: usize = 0;
    const pl = c.childByField(m, "ports").?.index;
    for (c.kids(pl)) |ch| if (!ch.is_token and std.mem.eql(u8, c.kindName(ch.index), "AnsiPort")) {
        n_ports += 1;
    };
    try std.testing.expectEqual(@as(usize, 8), n_ports);
    // Assignments inside always_ff are nonblocking. The first AssignStmt is inside always_comb ('=').
    // Every AssignStmt's op field is '=' or '<=', and at least one of them is '<='.
    var n_nb: usize = 0;
    for (c.nodes, 0..) |nd, i| if (std.mem.eql(u8, c.g.node_names[nd.kind], "AssignStmt")) {
        const op = c.tokenText(c.childByField(@intCast(i), "op").?.index);
        try std.testing.expect(std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "<="));
        if (std.mem.eql(u8, op, "<=")) n_nb += 1;
    };
    try std.testing.expectEqual(@as(usize, 5), n_nb);
}

test "lossless: comments, odd whitespace and trailing trivia survive" {
    const f = try Fixture.init();
    defer f.deinit();
    const src = "  // lead\n\tmodule /* a */ m ;\n\n  assign  x=y ;  // tail\nendmodule   \n\n";
    const res = try f.parse(src);
    try expectNoDiags(res);
    try std.testing.expect(try res.cst.?.roundTrip(f.arena.allocator()));
}

// ───────────────────────── Precedence and associativity ─────────────────────────

test "precedence: * binds tighter than +, + tighter than ==, == tighter than &&" {
    const f = try Fixture.init();
    defer f.deinit();
    try expectShape(f, "a + b * c", "(a + (b * c))");
    try expectShape(f, "a * b + c", "((a * b) + c)");
    try expectShape(f, "a + b == c && d", "(((a + b) == c) && d)");
    try expectShape(f, "a < b || c >= d", "((a < b) || (c >= d))");
    try expectShape(f, "a & b == c", "(a & (b == c))"); // SV: & binds looser than ==
    try expectShape(f, "a | b ^ c & d", "(a | (b ^ (c & d)))");
    try expectShape(f, "a << 1 + b", "(a << (1 + b))");
}

test "associativity: binary ops are left, ?: is right, ** is LEFT in SV" {
    const f = try Fixture.init();
    defer f.deinit();
    try expectShape(f, "a - b - c", "((a - b) - c)");
    try expectShape(f, "a ? b : c ? d : e", "(a ? b : (c ? d : e))");
    try expectShape(f, "a ** b ** c", "((a ** b) ** c)");
    try expectShape(f, "a ? b + 1 : c", "(a ? (b + 1) : c)");
}

test "unary: reductions and minus bind tighter than **, selects tighter than unary" {
    const f = try Fixture.init();
    defer f.deinit();
    try expectShape(f, "-a ** b", "((- a) ** b)");
    try expectShape(f, "&a && b", "((& a) && b)");
    try expectShape(f, "^a ^ b", "((^ a) ^ b)"); // unary reduction vs binary xor, distinguished by position
    try expectShape(f, "~|a[3:0]", "(~| (a ([ 3 : 0 ])))");
    try expectShape(f, "!a == b", "((! a) == b)");
}

test "CST fields: BinaryExpr has lhs/op/rhs, ConditionalExpr has mid" {
    const f = try Fixture.init();
    defer f.deinit();
    const r = try f.expr("s ? x + 1 : y");
    const c = r.c;
    try std.testing.expectEqualStrings("ConditionalExpr", c.kindName(r.n));
    try std.testing.expectEqualStrings("BinaryExpr", c.kindName(c.childByField(r.n, "mid").?.index));
    const add = c.childByField(r.n, "mid").?.index;
    try std.testing.expectEqualStrings("+", c.tokenText(c.childByField(add, "op").?.index));
    try std.testing.expectEqualStrings("NameExpr", c.kindName(c.childByField(add, "lhs").?.index));
}

// ───────────────────────── Ambiguities ─────────────────────────

test "ambiguity: `foo bar;` is a declaration, `foo bar (...);` an instance" {
    const f = try Fixture.init();
    defer f.deinit();
    const res = try f.parse(
        \\module top;
        \\  foo_t bar;
        \\  foo u1 (.clk(clk), .q());
        \\  foo #(8, .W(4)) u2 (a, b);
        \\endmodule
    );
    try expectNoDiags(res);
    const c = res.cst.?;
    try std.testing.expect(c.findKind(c.root, "VarDecl") != null);
    try std.testing.expect(c.findKind(c.root, "ModuleInst") != null);
    try std.testing.expect(c.findKind(c.root, "NamedConn") != null);
}

test "ambiguity: `parameter WIDTH = 8` and `input a, b` treat the identifier as a name" {
    const f = try Fixture.init();
    defer f.deinit();
    const res = try f.parse("module m #(parameter WIDTH = 8) (input a, b, input logic [WIDTH-1:0] d); endmodule");
    try expectNoDiags(res);
    const c = res.cst.?;
    const pp = c.findKind(c.root, "ParamAssign").?;
    try std.testing.expectEqualStrings("WIDTH", c.tokenText(c.childByField(pp, "name").?.index));
    try std.testing.expect(c.findKind(c.root, "NamedType") == null); // not misread as a type
}

test "ambiguity: `#(b)` is a neutral ExprArg by default, TypeArg with the typedef prescan hook" {
    const f = try Fixture.init();
    defer f.deinit();
    const src =
        \\typedef logic [3:0] nib_t;
        \\module m; fifo #(nib_t) u (); endmodule
    ;
    // Default (the hook always returns false): a neutral parse.
    const r1 = try f.parse(src);
    try expectNoDiags(r1);
    try std.testing.expect(r1.cst.?.findKind(r1.cst.?.root, "ExprArg") != null);
    try std.testing.expect(r1.cst.?.findKind(r1.cst.?.root, "TypeArg") == null);
    // With the prescan hook enabled, nib_t is recognized as a type.
    const a = f.arena.allocator();
    const lx = try zhdl.lexer.lex(a, &f.g, src);
    var pre = try zhdl.sv_hooks.TypeNamePrescan.init(a, &f.g, src, lx);
    const r2 = try zhdl.engine.parseTokens(a, &f.g, src, lx, .{ .hooks = pre.hooksFor() });
    try expectNoDiags(r2);
    try std.testing.expect(r2.cst.?.findKind(r2.cst.?.root, "TypeArg") != null);
}

test "@(*) is accepted although the lexer cuts '(*'" {
    const f = try Fixture.init();
    defer f.deinit();
    const res = try f.parse("module m; always @(*) y = a; always @* z = b; endmodule");
    try expectNoDiags(res);
}

// ───────────────────────── Error reporting ─────────────────────────

fn diagAt(res: zhdl.engine.ParseResult, src: []const u8, idx: usize) struct { line: u32, col: u32, msg: []const u8 } {
    const d = res.diagnostics[idx];
    const lc = zhdl.lexer.lineCol(src, d.offset);
    return .{ .line = lc.line, .col = lc.col, .msg = d.message };
}

test "syntax error: missing operand is reported at the ';' with 'expected expression'" {
    const f = try Fixture.init();
    defer f.deinit();
    const src =
        \\module m;
        \\  assign y = a + ;
        \\  assign z = b;
        \\endmodule
    ;
    const res = try f.parse(src);
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.len);
    const d = diagAt(res, src, 0);
    try std.testing.expectEqual(@as(u32, 2), d.line);
    try std.testing.expectEqual(@as(u32, 18), d.col);
    try std.testing.expectEqualStrings("expected expression, found ';'", d.msg);
    // Parsing resumes after recovery: the second assign is still there, the CST contains an Error node, and it is still lossless.
    const c = res.cst.?;
    try std.testing.expect(c.findKind(c.root, "Error") != null);
    try std.testing.expect(c.findKind(c.root, "ContinuousAssign") != null);
    try std.testing.expect(try c.roundTrip(f.arena.allocator()));
}

test "syntax error inside always block recovers at statement level" {
    const f = try Fixture.init();
    defer f.deinit();
    const src =
        \\module m;
        \\  always_ff @(posedge clk) begin
        \\    q <= ;
        \\    r <= d;
        \\  end
        \\  assign y = q;
        \\endmodule
    ;
    const res = try f.parse(src);
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.len);
    const d = diagAt(res, src, 0);
    try std.testing.expectEqual(@as(u32, 3), d.line);
    try std.testing.expectEqual(@as(u32, 10), d.col);
    const c = res.cst.?;
    try std.testing.expect(c.findKind(c.root, "ContinuousAssign") != null); // the following item was not swallowed
}

// ───────────────────────── Non-synthesizable syntax is rejected ─────────────────────────

test "non-synthesizable: `initial` block is rejected by the grammar" {
    const f = try Fixture.init();
    defer f.deinit();
    const src =
        \\module tb;
        \\  logic clk;
        \\  initial clk = 0;
        \\endmodule
    ;
    const res = try f.parse(src);
    try std.testing.expect(res.diagnostics.len >= 1);
    const d = diagAt(res, src, 0);
    try std.testing.expectEqual(@as(u32, 3), d.line);
    try std.testing.expectEqual(@as(u32, 3), d.col);
    try std.testing.expect(std.mem.indexOf(u8, d.msg, "found 'initial'") != null);
}

test "non-synthesizable: `#10` delay is rejected by the grammar" {
    const f = try Fixture.init();
    defer f.deinit();
    const src =
        \\module m;
        \\  always_ff @(posedge clk) begin
        \\    #10 q <= d;
        \\  end
        \\endmodule
    ;
    const res = try f.parse(src);
    try std.testing.expect(res.diagnostics.len >= 1);
    const d = diagAt(res, src, 0);
    try std.testing.expectEqual(@as(u32, 3), d.line);
    try std.testing.expectEqual(@as(u32, 5), d.col);
    try std.testing.expect(std.mem.indexOf(u8, d.msg, "found '#'") != null);
}

test "non-synthesizable: real literals are not tokens of this language" {
    const f = try Fixture.init();
    defer f.deinit();
    const res = try f.parse("module m; assign x = 1.5; endmodule");
    try std.testing.expect(res.diagnostics.len >= 1);
}

// ───────────────────────── The engine itself (independent of SV) ─────────────────────────

test "memoization: @memo expr is hit when {a,b} backtracks from replication" {
    const f = try Fixture.init();
    defer f.deinit();
    const res = try f.parse("module m; assign x = {a + b, c}; endmodule");
    try expectNoDiags(res);
    try std.testing.expect(res.stats.memo_hits > 0);
}

test "toy grammar: the engine is language-agnostic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: zhdl.gramc.Diag = .{};
    const g = try zhdl.gramc.compile(a,
        \\grammar calc;
        \\lexer { skip WS = [ \t\n]+ ; token Num = [0-9]+ ; punct [ "+" "-" "*" "^" "(" ")" ";" ] }
        \\parser {
        \\  prog <- stmt* EOF ;
        \\  stmt <- e:expr expect(';', "missing ';'") ;
        \\  atom <- Num => Lit / '(' ^ expr ')' => Paren ;
        \\  pratt expr (operand = atom) {
        \\    level left  { infix '+' '-' => Bin }
        \\    level left  { infix '*'     => Bin }
        \\    level right { infix '^'     => Bin }
        \\    level       { prefix '-'    => Neg }
        \\  }
        \\}
    , &d);
    const res = try zhdl.engine.parse(a, &g, "1 - 2 - 3; 2 ^ 3 ^ 4; -1 * 2;", .{});
    try expectNoDiags(res);
    try std.testing.expect(try res.cst.?.roundTrip(a));
    const bad = try zhdl.engine.parse(a, &g, "1 + 2 3;", .{});
    try std.testing.expectEqual(@as(usize, 1), bad.diagnostics.len);
    try std.testing.expect(std.mem.indexOf(u8, bad.diagnostics[0].message, "missing ';'") != null);
}

// ───────────────────────── Preprocessor + parser ─────────────────────────

const MemFs = struct {
    files: []const [2][]const u8,
    fn read(ctx: ?*anyopaque, a: std.mem.Allocator, path: []const u8) ?[]const u8 {
        _ = a;
        const self: *const MemFs = @ptrCast(@alignCast(ctx.?));
        for (self.files) |file| if (std.mem.eql(u8, file[0], path)) return file[1];
        return null;
    }
    fn loader(self: *const MemFs) zhdl.preproc.Loader {
        return .{ .ctx = @constCast(self), .read = read };
    }
};

const pp_defs = "`ifndef DEFS\n`define DEFS\n`define WIDTH 8\n`define REG(name, w=`WIDTH) logic [w-1:0] name``_q\n`endif\n";
const pp_top =
    \\`timescale 1ns/1ps
    \\`include "defs.svh"
    \\module top (input logic clk, output logic [`WIDTH-1:0] y);
    \\  `REG(cnt);
    \\`ifdef USE_BAD
    \\  `define BAD(x) (x +)
    \\  assign y = `BAD(cnt_q);
    \\`else
    \\  assign y = cnt_q;
    \\`endif
    \\  always_ff @(posedge clk) cnt_q <= cnt_q + 1;
    \\endmodule
    \\
;

test "preprocessor + parser: include, macros, token origins, lossless" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const fs: MemFs = .{ .files = &.{ .{ "rtl/defs.svh", pp_defs }, .{ "rtl/top.sv", pp_top } } };
    var pp = zhdl.preproc.Preprocessor.init(a, .{}, fs.loader(), &.{});
    const u = (try zhdl.frontend.parseFile(a, &f.g, &pp, "rtl/top.sv", .{})).?;
    try std.testing.expectEqual(@as(usize, 0), pp.diags.items.len);
    try expectNoDiags(u.result);
    try std.testing.expect(try u.roundTrip(a));
    // The declaration token for `cnt_q` comes from expanding `REG, and points back to line 4 of top.sv.
    const origins = try u.tokenOrigins(a);
    var found = false;
    for (u.result.lex.tokens, origins) |t, o| {
        if (!std.mem.eql(u8, u.text.text[t.start..t.end], "cnt_q")) continue;
        try std.testing.expect(o.expansion != 0);
        try std.testing.expectEqualStrings("rtl/top.sv", pp.files.items[o.file].path);
        try std.testing.expectEqual(@as(u32, 4), pp.files.items[o.file].lineCol(o.offset).line);
        found = true;
        break;
    }
    try std.testing.expect(found);
    try std.testing.expectEqualStrings("timescale", pp.recorded.items[0].name);
}

test "preprocessor + parser: syntax error inside macro expansion reports the call site and chain" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const fs: MemFs = .{ .files = &.{ .{ "rtl/defs.svh", pp_defs }, .{ "rtl/top.sv", pp_top } } };
    var pp = zhdl.preproc.Preprocessor.init(a, .{}, fs.loader(), &.{});
    try pp.defineFromCli("USE_BAD");
    const u = (try zhdl.frontend.parseFile(a, &f.g, &pp, "rtl/top.sv", .{})).?;
    try std.testing.expectEqual(@as(usize, 1), u.result.diagnostics.len);
    var w: std.Io.Writer.Allocating = .init(a);
    try zhdl.frontend.writeParseDiags(&w.writer, u);
    const txt = w.written();
    try std.testing.expect(std.mem.startsWith(u8, txt, "rtl/top.sv:7:14: error: expected expression, found ')'"));
    try std.testing.expect(std.mem.indexOf(u8, txt, "in expansion of macro `BAD (defined at rtl/top.sv:6:11)") != null);
}

// ───────────────────────── v0.3 grammar coverage ─────────────────────────

const features_src = @embedFile("features.sv");

test "features.sv: every v0.3 construct parses, round-trips, and produces the expected node kinds" {
    const f = try Fixture.init();
    defer f.deinit();
    const res = try f.parse(features_src);
    try expectNoDiags(res);
    const c = res.cst.?;
    try std.testing.expect(try c.roundTrip(f.arena.allocator()));
    const kinds = [_][]const u8{
        "PackageDecl",   "InterfaceDecl",      "ModportDecl",     "NonAnsiPortList",     "PortDecl",
        "InterfacePort", "EnumType",           "StructUnionType", "TypedefDecl",         "TypeParamPort",
        "FunctionDecl",  "TaskDecl",           "WhileStmt",       "DoWhileStmt",         "ForStmt",
        "ForeachStmt",   "RepeatStmt",         "IncDecStmt",      "LoopGenerate",        "IfGenerate",
        "CaseGenerate",  "GenerateRegion",     "GenvarDecl",      "StreamExpr",          "ReplExpr",
        "ConcatExpr",    "AssignmentPattern",  "CastExpr",        "InsideExpr",          "WildcardConn",
        "NamedParamArg", "PositionalParamArg", "TypeArg",         "ConcurrentAssertion", "ImmediateAssertion",
        "PropertyDecl",  "SequenceDecl",       "DefaultClocking", "DefaultDisable",      "ImplicationProp",
        "DelaySeq",      "RepetitionSeq",      "ElabTask",        "PackageExportDecl",
    };
    // Note: the empty connection in u(a, , b) is an "empty node" and is dropped by the CST rules; its position can still be recovered from the comma token.
    for (kinds) |k| {
        if (c.findKind(c.root, k) == null) {
            std.debug.print("missing node kind {s}\n", .{k});
            return error.TestExpectedEqual;
        }
    }
}

/// Parse `assert property (<body>);` and return the fully parenthesized form of the property expression (used to check assertion-operator precedence).
fn propShapeRt(f: *Fixture, body: []const u8) ![]const u8 {
    const src = try std.fmt.allocPrint(f.arena.allocator(), "module m; assert property ({s}); endmodule\n", .{body});
    const res = try f.parse(src);
    try expectNoDiags(res);
    const c = res.cst.?;
    const spec = c.findKind(c.root, "PropertySpec").?;
    const prop = c.childByField(spec, "prop").?.index;
    var out: std.Io.Writer.Allocating = .init(f.arena.allocator());
    try sexprAny(&c, prop, &out.writer);
    return out.written();
}

fn sexprAny(c: *const Cst, n: u32, w: *std.Io.Writer) !void {
    const kids = c.kids(n);
    const leafy = std.mem.eql(u8, c.kindName(n), "NameExpr") or std.mem.eql(u8, c.kindName(n), "NumberLit");
    if (!leafy) try w.writeAll("(");
    for (kids, 0..) |ch, i| {
        if (i > 0 and !leafy) try w.writeAll(" ");
        if (ch.is_token) try w.writeAll(c.tokenText(ch.index)) else try sexprAny(c, ch.index, w);
    }
    if (!leafy) try w.writeAll(")");
}

test "property operators follow IEEE 1800 table 16-3" {
    const f = try Fixture.init();
    defer f.deinit();
    // |-> is loosest (and right-associative), ## binds tighter than and/or, and [*] is tightest.
    for ([_][2][]const u8{
        .{ "a |-> b ##1 c or d", "(a |-> ((b (## 1) c) or d))" }, // |-> is loosest; ## binds tighter than or
        .{ "a |-> b |=> c", "(a |-> (b |=> c))" }, // implication is right-associative
        .{ "a [*2] ##[1:$] b", "((a ([* 2 ])) (## [ 1 : $ ]) b)" }, // repetition binds tightest
        .{ "not a and b", "((not a) and b)" }, // not binds tighter than and
        .{ "a && b |-> c", "((a && b) |-> c)" }, // && is an expression operator: the whole thing is an atom of the property
    }) |cs| try std.testing.expectEqualStrings(cs[1], try propShapeRt(f, cs[0]));
}

test "a non-synthesizable item is reported and skipped; the rest of the module still parses" {
    const f = try Fixture.init();
    defer f.deinit();
    const res = try f.parse(
        \\module m (input logic a, output logic y);
        \\  initial begin
        \\    y = 0;
        \\  end
        \\  assign y = a;
        \\endmodule
        \\
    );
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.len);
    try std.testing.expect(std.mem.indexOf(u8, res.diagnostics[0].message, "found 'initial'") != null);
    const c = res.cst.?;
    try std.testing.expect(try c.roundTrip(f.arena.allocator()));
    try std.testing.expect(c.findKind(c.root, "ContinuousAssign") != null); // the assign was not swallowed
}

test "excluded (non-synthesizable) constructs are rejected by the grammar itself" {
    const f = try Fixture.init();
    defer f.deinit();
    const cases = [_]struct { src: []const u8, found: []const u8 }{
        .{ .src = "module m; always forever x = 1; endmodule\n", .found = "'forever'" },
        .{ .src = "module m; always_comb begin fork x = 1; join end endmodule\n", .found = "'fork'" },
        .{ .src = "module m; string s; endmodule\n", .found = "'string'" },
        .{ .src = "class c; endclass\n", .found = "'class'" },
        .{ .src = "module m; final x = 1; endmodule\n", .found = "'final'" },
        .{ .src = "module m; always_comb begin wait (a) x = 1; end endmodule\n", .found = "'wait'" },
        .{ .src = "module m; real r; endmodule\n", .found = "'real'" },
    };
    for (cases) |cs| {
        const res = try f.parse(cs.src);
        if (res.diagnostics.len == 0) {
            std.debug.print("accepted but should be rejected: {s}", .{cs.src});
            return error.TestExpectedEqual;
        }
        if (std.mem.indexOf(u8, res.diagnostics[0].message, cs.found) == null) {
            std.debug.print("{s} -> {s}\n", .{ cs.src, res.diagnostics[0].message });
            return error.TestExpectedEqual;
        }
        if (res.cst) |c| try std.testing.expect(try c.roundTrip(f.arena.allocator()));
    }
}

// ───────────────────────── Generated parser ─────────────────────────

test "generated parser: comptime IR equals the runtime-compiled grammar" {
    const f = try Fixture.init();
    defer f.deinit();
    const G = sv_parser.grammar;
    try std.testing.expectEqual(f.g.exprs.len, G.exprs.len);
    try std.testing.expectEqual(f.g.rules.len, G.rules.len);
    for (f.g.token_names, G.token_names) |x, y| try std.testing.expectEqualStrings(x, y);
    for (f.g.node_names, G.node_names) |x, y| try std.testing.expectEqualStrings(x, y);
    try std.testing.expectEqualSlices(u32, f.g.lex.trans, G.lex.trans);
}

test "generated parser produces identical results to the interpreter (valid input, errors, recovery)" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const inputs = [_][]const u8{
        counter_src,
        features_src,
        "module m; assign x = a + ; endmodule\n", // syntax error
        "module m;\n  initial x = 1;\n  assign y = 2;\nendmodule\n", // bad_module_item recovery
        "module m; always_comb begin x = ; y = 1; end endmodule\n", // statement-level recovery
        "module m (input a; endmodule\n", // header error → top-level recovery
        "module m; assign x = 3.14; endmodule\n", // lexical error
    };
    for (inputs) |src| {
        const r1 = try zhdl.engine.parse(a, &f.g, src, .{});
        const r2 = try sv_parser.Parser.parse(a, src, .{});
        if (try zhdl.frontend.diffResults(a, r1, r2)) |d| {
            std.debug.print("difference on input {s}: {s}\n", .{ src[0..@min(src.len, 40)], d });
            return error.TestExpectedEqual;
        }
    }
    // Self-check: the diff really does notice a difference.
    const x = try zhdl.engine.parse(a, &f.g, "module m; endmodule\n", .{});
    const y = try sv_parser.Parser.parse(a, "module n; endmodule\n", .{});
    const z = try sv_parser.Parser.parse(a, "module m; wire w; endmodule\n", .{});
    try std.testing.expect(try zhdl.frontend.diffResults(a, x, y) == null); // only the identifier text differs; the structure is the same
    try std.testing.expect(try zhdl.frontend.diffResults(a, x, z) != null);
}

// ───────────────────────── Semantic layer (CST → AST, names) ─────────────────────────

const ibex_pkg_src = @embedFile("ibex_pkg.sv");
const ibex_alu_src = @embedFile("ibex_alu.sv");
const ibex_counter_src = @embedFile("ibex_counter.sv");

fn noFile(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) ?[]const u8 {
    return null;
}

fn holdCst(res: *zhdl.engine.ParseResult) *const Cst {
    return if (res.cst) |*c| c else unreachable;
}

fn analyzeSrcs(f: *Fixture, srcs: []const []const u8) !zhdl.sem.Analysis {
    const a = f.arena.allocator();
    const csts = try a.alloc(*const Cst, srcs.len);
    for (srcs, 0..) |src, i| {
        const held = try a.create(zhdl.engine.ParseResult);
        held.* = try f.parse(src);
        try expectNoDiags(held.*);
        csts[i] = holdCst(held);
    }
    return zhdl.sem.analyzeUnits(a, csts);
}

fn pathEq(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

fn dumpUnresolved(an: *const zhdl.sem.Analysis) void {
    for (an.diags) |d| std.debug.print("diag {s}: {s}\n", .{ @tagName(d.kind), d.message });
    for (an.units, 0..) |*u, ui| {
        for (u.exprs.items) |e| {
            if (e != .name or !e.name.bind or e.name.resolved != .none) continue;
            std.debug.print("unit {d} name", .{ui});
            for (e.name.path.segments) |s| std.debug.print("::{s}", .{s});
            std.debug.print("\n", .{});
        }
        for (u.types.items) |t| {
            if (t != .named or !t.named.bind or t.named.resolved != .none) continue;
            std.debug.print("unit {d} type", .{ui});
            for (t.named.path.segments) |s| std.debug.print("::{s}", .{s});
            std.debug.print("\n", .{});
        }
    }
}

fn expectClean(an: *const zhdl.sem.Analysis) !void {
    var n: usize = 0;
    for (an.units) |*u| n += zhdl.sem.unresolvedCount(u);
    if (n != 0) {
        dumpUnresolved(an);
        std.debug.print("unresolved count {d}\n", .{n});
        return error.TestExpectedEqual;
    }
}

fn unitWith(an: *const zhdl.sem.Analysis, name: []const u8, kind: zhdl.ast.SymKind) !*const zhdl.ast.Ast {
    for (an.units) |*u| if (u.findSymbol(name, kind) != null) return u;
    std.debug.print("missing {s} {s}\n", .{ @tagName(kind), name });
    return error.TestExpectedEqual;
}

fn expectSym(tree: *const zhdl.ast.Ast, name: []const u8, kind: zhdl.ast.SymKind) !void {
    if (tree.findSymbol(name, kind) == null) {
        std.debug.print("missing symbol {s} ({s})\n", .{ name, @tagName(kind) });
        return error.TestExpectedEqual;
    }
}

fn expectName(
    an: *const zhdl.sem.Analysis,
    tree: *const zhdl.ast.Ast,
    segs: []const []const u8,
    kind: zhdl.ast.SymKind,
) !void {
    for (tree.exprs.items) |e| {
        if (e != .name or !e.name.bind or !pathEq(e.name.path.segments, segs)) continue;
        const sym = zhdl.sem.resolvedSymbol(&an.lib, tree, e.name.unit, e.name.resolved) orelse continue;
        if (sym.kind == kind) return;
    }
    std.debug.print("name not bound as {s}\n", .{@tagName(kind)});
    return error.TestExpectedEqual;
}

fn expectNamedType(
    an: *const zhdl.sem.Analysis,
    tree: *const zhdl.ast.Ast,
    segs: []const []const u8,
    kind: zhdl.ast.SymKind,
) !void {
    for (tree.types.items) |t| {
        if (t != .named or !pathEq(t.named.path.segments, segs)) continue;
        const sym = zhdl.sem.resolvedSymbol(&an.lib, tree, t.named.unit, t.named.resolved) orelse continue;
        if (sym.kind == kind) return;
    }
    std.debug.print("named type not bound as {s}\n", .{@tagName(kind)});
    return error.TestExpectedEqual;
}

test "semantic: counter.sv resolves params, ports, and WIDTH in a parameter dimension" {
    const f = try Fixture.init();
    defer f.deinit();
    const an = try analyzeSrcs(f, &.{counter_src});
    try expectClean(&an);
    const tree = try unitWith(&an, "counter", .module);
    try expectSym(tree, "WIDTH", .value_param);
    try expectSym(tree, "STEP", .value_param);
    try expectSym(tree, "clk", .port);
    try expectSym(tree, "q", .port);
    try expectSym(tree, "next_q", .var_);

    const step = tree.sym(tree.findSymbol("STEP", .value_param).?).?;
    const ty_i = zhdl.ast.indexOf(step.ty) orelse return error.TestExpectedEqual;
    try std.testing.expect(tree.types.items[ty_i] == .implicit);
    const dims = tree.types.items[ty_i].implicit.packed_dims;
    try std.testing.expect(dims.len >= 1);
    const hi_i = zhdl.ast.indexOf(dims[0].hi) orelse return error.TestExpectedEqual;
    try std.testing.expect(tree.exprs.items[hi_i] == .binary);
    const lhs_i = zhdl.ast.indexOf(tree.exprs.items[hi_i].binary.lhs) orelse return error.TestExpectedEqual;
    const nm = tree.exprs.items[lhs_i].name;
    try std.testing.expect(pathEq(nm.path.segments, &.{"WIDTH"}));
    const width = zhdl.sem.resolvedSymbol(&an.lib, tree, nm.unit, nm.resolved) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(zhdl.ast.SymKind.value_param, width.kind);
    try std.testing.expectEqualStrings("WIDTH", width.name);
}

test "semantic: import p::* binds typedef t, and #(t) is reclassified as a type argument" {
    const f = try Fixture.init();
    defer f.deinit();
    const src =
        \\package p;
        \\  typedef logic [3:0] t;
        \\  localparam t X = 0;
        \\endpackage
        \\module m;
        \\  import p::*;
        \\  t y;
        \\  fifo #(t) u();
        \\endmodule
        \\
    ;
    const an = try analyzeSrcs(f, &.{src});
    try expectClean(&an);
    const tree = try unitWith(&an, "m", .module);
    try expectSym(tree, "t", .typedef);
    try expectSym(tree, "y", .var_);
    try expectNamedType(&an, tree, &.{"t"}, .typedef);

    var saw_type_arg = false;
    for (tree.items.items) |it| {
        if (it != .inst) continue;
        try std.testing.expectEqualStrings("fifo", it.inst.mod_name);
        try std.testing.expect(it.inst.params.len >= 1);
        switch (it.inst.params[0]) {
            .type_arg => |tid| {
                const ti = zhdl.ast.indexOf(tid) orelse return error.TestExpectedEqual;
                const ty = tree.types.items[ti].named;
                try std.testing.expect(pathEq(ty.path.segments, &.{"t"}));
                const sym = zhdl.sem.resolvedSymbol(&an.lib, tree, ty.unit, ty.resolved).?;
                try std.testing.expectEqual(zhdl.ast.SymKind.typedef, sym.kind);
                saw_type_arg = true;
            },
            else => return error.TestExpectedEqual,
        }
    }
    try std.testing.expect(saw_type_arg);
}

test "semantic: opcode_e'(x) is a type cast and 32'(x) is a width cast" {
    const f = try Fixture.init();
    defer f.deinit();
    const src =
        \\module m;
        \\  typedef enum logic [5:0] { OP_ADD } opcode_e;
        \\  logic [5:0] x;
        \\  logic [5:0] a;
        \\  logic [31:0] b;
        \\  assign a = opcode_e'(x);
        \\  assign b = 32'(x);
        \\endmodule
        \\
    ;
    const an = try analyzeSrcs(f, &.{src});
    try expectClean(&an);
    const tree = try unitWith(&an, "m", .module);
    var saw_type = false;
    var saw_width = false;
    for (tree.exprs.items) |e| {
        if (e != .cast) continue;
        if (e.cast.style == .type_cast) {
            const ti = zhdl.ast.indexOf(e.cast.type_part) orelse continue;
            if (tree.types.items[ti] != .named) continue;
            const ty = tree.types.items[ti].named;
            if (!pathEq(ty.path.segments, &.{"opcode_e"})) continue;
            const sym = zhdl.sem.resolvedSymbol(&an.lib, tree, ty.unit, ty.resolved).?;
            try std.testing.expectEqual(zhdl.ast.SymKind.typedef, sym.kind);
            saw_type = true;
        } else if (e.cast.style == .width_cast) {
            const wi = zhdl.ast.indexOf(e.cast.width) orelse continue;
            if (tree.exprs.items[wi] != .number) continue;
            if (!std.mem.eql(u8, tree.exprs.items[wi].number, "32")) continue;
            saw_width = true;
        }
    }
    try std.testing.expect(saw_type);
    try std.testing.expect(saw_width);
}

test "semantic: a missing package is a diagnostic and analysis still returns" {
    const f = try Fixture.init();
    defer f.deinit();
    const src =
        \\module m;
        \\  import missing_pkg::*;
        \\  logic x;
        \\endmodule
        \\
    ;
    const an = try analyzeSrcs(f, &.{src});
    const tree = try unitWith(&an, "m", .module);
    try std.testing.expect(zhdl.sem.unresolvedCount(tree) > 0);
    var saw = false;
    for (an.diags) |d| if (d.kind == .unresolved_package) {
        saw = true;
    };
    try std.testing.expect(saw);
}

test "semantic: ibex_pkg and ibex_alu resolve package types and enum members" {
    const f = try Fixture.init();
    defer f.deinit();
    const an = try analyzeSrcs(f, &.{ ibex_pkg_src, ibex_alu_src });
    try expectClean(&an);
    try std.testing.expect(an.lib.find("ibex_pkg") != null);
    const pkg = try unitWith(&an, "ibex_pkg", .package);
    try expectSym(pkg, "alu_op_e", .typedef);
    const alu = try unitWith(&an, "ibex_alu", .module);
    try expectName(&an, alu, &.{"ALU_ADD"}, .enum_member);
    try expectName(&an, alu, &.{"RV32BNone"}, .enum_member);
    try expectNamedType(&an, alu, &.{ "ibex_pkg", "rv32b_e" }, .typedef);
}

test "semantic: ibex_counter lowers and resolves after preprocessing" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var pp = zhdl.preproc.Preprocessor.init(a, .{}, .{ .ctx = null, .read = noFile }, &.{});
    const out = try pp.processText("ibex_counter.sv", ibex_counter_src);
    const an = try analyzeSrcs(f, &.{ ibex_pkg_src, out.text });
    try expectClean(&an);
    _ = try unitWith(&an, "ibex_counter", .module);
    _ = try unitWith(&an, "ibex_pkg", .package);
}
