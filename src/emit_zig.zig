//! emit_zig.zig — 把 Grammar IR 序列化成 Zig 源码（gramc --emit-zig）。
//!
//! 生成的文件形如：
//!
//!     const ir = @import("zhdl").ir;
//!     pub const grammar: ir.Grammar = .{ .name = "sv_subset", .exprs = &[_]ir.Expr{ ... }, ... };
//!
//! 为什么要在构建时生成、而不是在 comptime 直接跑 gramc：
//!   gramc 需要分配器、哈希表、NFA→DFA 子集构造（几十万次操作），在 Zig 的 comptime
//!   求值器里既慢（每次编译都要重跑）又容易撞上 @setEvalBranchQuota 和"comptime 不能用堆"的限制。
//!   所以分两步：build.zig 先运行 gramc 得到"纯数据"的 IR（.zig 文件，进构建缓存），
//!   然后 generated.zig 在 comptime 读这份数据、为每条规则/每个表达式生成专门的代码。
//!   改了 .gram 之后 `zig build` 会自动重新生成，不需要手工步骤。

const std = @import("std");
const ir = @import("ir.zig");

pub fn emit(w: *std.Io.Writer, g: *const ir.Grammar, source_name: []const u8) !void {
    try w.print(
        \\// 由 gramc --emit-zig 从 {s} 生成。不要手工修改：改 .gram 然后重新 zig build。
        \\const ir = @import("zhdl").ir;
        \\
        \\pub const grammar: ir.Grammar = .{{
        \\
    , .{source_name});
    try w.print("    .name = \"{f}\",\n", .{std.zig.fmtString(g.name)});
    try w.print("    .start = {d},\n", .{g.start});

    try w.writeAll("    .exprs = &[_]ir.Expr{\n");
    for (g.exprs, 0..) |e, i| {
        try w.writeAll("        ");
        switch (e) {
            .empty => try w.writeAll(".empty"),
            .any_token => try w.writeAll(".any_token"),
            .cut => try w.writeAll(".cut"),
            .token => |k| try w.print(".{{ .token = {d} }}", .{k}),
            .rule => |r| try w.print(".{{ .rule = {d} }}", .{r}),
            .seq => |r| try w.print(".{{ .seq = .{{ .start = {d}, .len = {d} }} }}", .{ r.start, r.len }),
            .choice => |r| try w.print(".{{ .choice = .{{ .start = {d}, .len = {d} }} }}", .{ r.start, r.len }),
            .star => |x| try w.print(".{{ .star = {d} }}", .{x}),
            .plus => |x| try w.print(".{{ .plus = {d} }}", .{x}),
            .opt => |x| try w.print(".{{ .opt = {d} }}", .{x}),
            .and_pred => |x| try w.print(".{{ .and_pred = {d} }}", .{x}),
            .not_pred => |x| try w.print(".{{ .not_pred = {d} }}", .{x}),
            .expect => |x| try w.print(".{{ .expect = .{{ .inner = {d}, .message = \"{f}\" }} }}", .{ x.inner, std.zig.fmtString(x.message) }),
            .hook => |h| try w.print(".{{ .hook = .{{ .hook = {d}, .peek = {d}, .negate = {} }} }}", .{ h.hook, h.peek, h.negate }),
            .field => |f| try w.print(".{{ .field = .{{ .id = {d}, .inner = {d} }} }}", .{ f.id, f.inner }),
            .node => |n| try w.print(".{{ .node = .{{ .kind = {d}, .inner = {d} }} }}", .{ n.kind, n.inner }),
            .pratt => |p| try w.print(".{{ .pratt = {d} }}", .{p}),
        }
        try w.print(", // {d}\n", .{i});
    }
    try w.writeAll("    },\n");

    try w.writeAll("    .lists = &[_]ir.ExprId{");
    try ints(w, ir.ExprId, g.lists);
    try w.writeAll("},\n");

    try w.writeAll("    .rules = &[_]ir.Rule{\n");
    for (g.rules) |r| {
        try w.print("        .{{ .name = \"{f}\", .body = {d}, .node_kind = ", .{ std.zig.fmtString(r.name), r.body });
        if (r.node_kind) |k| try w.print("{d}", .{k}) else try w.writeAll("null");
        try w.print(", .memo = {}, .elide = {}, .label = ", .{ r.memo, r.elide });
        try optStr(w, r.label);
        try w.writeAll(", .recover = &[_]ir.TokenKind{");
        try ints(w, ir.TokenKind, r.recover);
        try w.writeAll("}, .recover_consume = &[_]bool{");
        for (r.recover_consume, 0..) |b, i| try w.print("{s}{}", .{ if (i > 0) ", " else "", b });
        try w.print("}}, .line = {d} }},\n", .{r.line});
    }
    try w.writeAll("    },\n");

    try w.writeAll("    .pratts = &[_]ir.Pratt{\n");
    for (g.pratts) |pt| {
        try w.print("        .{{ .operand = {d}, .label = ", .{pt.operand});
        try optStr(w, pt.label);
        try w.writeAll(", .entries = &[_]ir.OpEntry{\n");
        for (pt.entries) |en| try w.print("            .{{ .form = .{t}, .level = {d}, .assoc = .{t}, .pattern = {d}, .node_kind = {d} }},\n", .{ en.form, en.level, en.assoc, en.pattern, en.node_kind });
        try w.writeAll("        } },\n");
    }
    try w.writeAll("    },\n");

    try strList(w, "hook_names", g.hook_names);
    try strList(w, "token_names", g.token_names);
    try strList(w, "node_names", g.node_names);
    try strList(w, "field_names", g.field_names);

    try w.writeAll("    .lex = .{\n        .trans = &[_]u32{");
    try ints(w, u32, g.lex.trans);
    try w.writeAll("},\n        .accept = &[_]ir.TokenKind{");
    try ints(w, ir.TokenKind, g.lex.accept);
    try w.writeAll("},\n        .skip = &[_]bool{");
    for (g.lex.skip, 0..) |b, i| try w.print("{s}{}", .{ if (i > 0) ", " else "", b });
    try w.writeAll("},\n        .keywords = &[_]ir.Keyword{\n");
    for (g.lex.keywords) |kw| try w.print("            .{{ .text = \"{f}\", .kind = {d} }},\n", .{ std.zig.fmtString(kw.text), kw.kind });
    try w.writeAll("        },\n        .keyword_base = ");
    if (g.lex.keyword_base) |kb| try w.print("{d}", .{kb}) else try w.writeAll("null");
    try w.writeAll(",\n    },\n");

    try w.writeAll("    .brackets = &[_][2]ir.TokenKind{");
    for (g.brackets, 0..) |br, i| try w.print("{s}.{{ {d}, {d} }}", .{ if (i > 0) ", " else "", br[0], br[1] });
    try w.writeAll("},\n");
    try w.print("    .memo_mode = .{t},\n", .{g.memo_mode});
    try w.print("    .f_lhs = {d},\n    .f_rhs = {d},\n    .f_op = {d},\n    .f_operand = {d},\n", .{ g.f_lhs, g.f_rhs, g.f_op, g.f_operand });
    try w.writeAll("};\n");
}

fn ints(w: *std.Io.Writer, comptime T: type, xs: []const T) !void {
    for (xs, 0..) |x, i| {
        if (i % 32 == 0) try w.writeAll("\n       ");
        // 不可达状态等哨兵值用十进制原样写出（maxInt 也是合法字面量）
        try w.print(" {d},", .{x});
    }
    if (xs.len > 0) try w.writeAll("\n    ");
}

fn optStr(w: *std.Io.Writer, s: ?[]const u8) !void {
    if (s) |x| try w.print("\"{f}\"", .{std.zig.fmtString(x)}) else try w.writeAll("null");
}

fn strList(w: *std.Io.Writer, name: []const u8, xs: []const []const u8) !void {
    try w.print("    .{s} = &[_][]const u8{{\n", .{name});
    for (xs) |x| try w.print("        \"{f}\",\n", .{std.zig.fmtString(x)});
    try w.writeAll("    },\n");
}
