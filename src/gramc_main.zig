//! gramc: check and summarize a .gram grammar (compile it to a Grammar IR, without parsing any input).
//!
//!   gramc <grammar.gram> [--rules]
//!   gramc <grammar.gram> --emit-zig <out.zig>    Serialize the IR to Zig source (build.zig uses this to generate the comptime parser)
//!
//! Grammar errors (syntax errors, undefined rules/tokens, left recursion, empty loops, …) are reported as file:line:col.

const std = @import("std");
const zhdl = @import("zhdl");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var out_buf: [16 * 1024]u8 = undefined;
    var out_fw: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_fw.interface;

    if (args.len < 2) {
        try out.writeAll("usage: gramc <grammar.gram> [--rules]\n");
        try out.flush();
        std.process.exit(2);
    }
    const path = args[1];
    const show_rules = args.len > 2 and std.mem.eql(u8, args[2], "--rules");
    const emit_path: ?[]const u8 = if (args.len > 3 and std.mem.eql(u8, args[2], "--emit-zig")) args[3] else null;
    const src = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20));

    var d: zhdl.gramc.Diag = .{};
    const g = zhdl.gramc.compile(a, src, &d) catch |e| switch (e) {
        error.GrammarError => {
            try out.print("{s}:{d}:{d}: grammar error: {s}\n", .{ path, d.line, d.col, d.msg });
            try out.flush();
            std.process.exit(1);
        },
        else => return e,
    };
    if (emit_path) |ep| {
        var aw: std.Io.Writer.Allocating = .init(a);
        try zhdl.emit_zig.emit(&aw.writer, &g, std.fs.path.basename(path));
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ep, .data = aw.written() });
        return;
    }
    const n_states = g.lex.accept.len;
    var n_memo: usize = 0;
    for (g.rules) |r| if (r.memo) {
        n_memo += 1;
    };
    var n_ops: usize = 0;
    for (g.pratts) |pt| n_ops += pt.entries.len;
    try out.print(
        \\grammar {s}: OK
        \\  rules:        {d} ({d} @memo)
        \\  token kinds:  {d}  (DFA: {d} states)
        \\  CST kinds:    {d}
        \\  fields:       {d}
        \\  pratt tables: {d} ({d} operator entries)
        \\  IR exprs:     {d}
        \\
    , .{ g.name, g.rules.len, n_memo, g.token_names.len, n_states, g.node_names.len, g.field_names.len, g.pratts.len, n_ops, g.exprs.len });
    if (show_rules) for (g.rules) |r| {
        try out.print("  {s:<24} node={s}{s}{s}\n", .{
            r.name,
            if (r.node_kind) |k| g.node_names[k] else "-",
            if (r.memo) " @memo" else "",
            if (r.recover.len > 0) " @recover" else "",
        });
    };
    try out.flush();
}
