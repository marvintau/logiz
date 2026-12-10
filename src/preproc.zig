//! preproc.zig — SystemVerilog 预处理器（IEEE 1800-2023 第 22 章），在词法/解析之前独立运行。
//!
//! 设计：
//!   * 按文本工作：输入是源文件，输出是一段"展开后的文本"＋一张 source map。
//!     之后的词法器、解析器完全不知道预处理器的存在（它们只看展开后的文本）。
//!   * source map：输出文本被切成若干 Segment，每段指回某个"缓冲区"（源文件或一次宏展开的文本）
//!     中的位置。宏展开记录 Expansion{宏名, 定义位置, 调用位置}，调用位置本身又是一个缓冲区位置，
//!     所以任何输出字节都能还原出 "file:line:col" 加完整的展开链。
//!   * 无损：每个源文件的每一个字节都被记录在一个 FileSpan 里（copied / directive / inactive /
//!     macro_call），并且这些 span 首尾相接覆盖整个文件——测试会检查这一点。
//!   * 语言无关的部分（指令前缀字符、注释和字符串语法、转义标识符）放在 Config 里；
//!     指令名本身（define/ifdef/include……）按 SV 实现。
//!
//! 支持：`define（带参数与默认参数）、`undef、`undefineall、`ifdef/`ifndef/`elsif/`else/`endif
//! （含 1800-2023 的 `ifdef (A && !B) 表达式）、`include "f" / <f>（-I 搜索路径、循环检测、深度限制）、
//! `timescale、`default_nettype、`resetall、`celldefine、`endcelldefine、`unconnected_drive、
//! `nounconnected_drive、`pragma、`line、`begin_keywords、`end_keywords（记录，不影响解析）、
//! `__FILE__、`__LINE__、宏体里的 `` 粘贴、`" 字符串化、`\`" 转义引号、行尾 \ 续行、-D 预定义宏。

const std = @import("std");

pub const Config = struct {
    directive_char: u8 = '`',
    line_comment: []const u8 = "//",
    block_open: []const u8 = "/*",
    block_close: []const u8 = "*/",
    string_quote: u8 = '"',
    /// 转义标识符的起始字符（SV：\foo 一直到空白）；null = 语言没有这种东西
    escaped_ident: ?u8 = '\\',
    /// 把 `// pragma translate_off` … `// pragma translate_on` 之间的文本当作不生效区域
    /// （也认 synopsys / synthesis 前缀）。这是综合工具的通行约定：被包起来的是仿真专用代码。
    /// 默认打开（Marv 2026-12-10 的决定），CLI 用 --no-translate-off 关闭。
    honor_translate_off: bool = true,
    max_include_depth: u32 = 64,
    max_expansion_depth: u32 = 256,
};

/// 读文件的接口：CLI 用真实文件系统，测试用内存里的文件表。
pub const Loader = struct {
    ctx: ?*anyopaque,
    /// 找不到返回 null
    read: *const fn (ctx: ?*anyopaque, a: std.mem.Allocator, path: []const u8) ?[]const u8,
};

pub const FileId = u16;
pub const BufId = u32;
pub const no_buf: BufId = std.math.maxInt(BufId);

/// 某个缓冲区里的一个位置。
pub const TextRef = struct { buf: BufId, offset: u32 };

pub const SourceFile = struct {
    path: []const u8,
    text: []const u8,
    line_starts: []const u32,

    pub fn lineCol(f: SourceFile, off: u32) struct { line: u32, col: u32 } {
        // 二分查找 off 所在的行
        var lo: usize = 0;
        var hi: usize = f.line_starts.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (f.line_starts[mid] <= off) lo = mid else hi = mid;
        }
        return .{ .line = @intCast(lo + 1), .col = off - f.line_starts[lo] + 1 };
    }
};

pub const Buffer = struct {
    text: []const u8,
    kind: union(enum) { file: FileId, expansion: u32 },
};

pub const Expansion = struct {
    macro: []const u8,
    /// 宏体在定义处的位置（-D 定义的宏为 no_buf）
    def: TextRef,
    /// 调用点（反引号所在位置），可能在另一个展开里
    call: TextRef,
};

/// 输出文本 [out_start, out_end) 来自 buf 的 [buf_offset, …)。
pub const Segment = struct { out_start: u32, out_end: u32, buf: BufId, buf_offset: u32 };

pub const SpanKind = enum { copied, directive, inactive, macro_call };
/// 源文件里的一段，以及它的去向。
pub const FileSpan = struct { file: FileId, start: u32, end: u32, kind: SpanKind };

pub const Recorded = struct {
    /// "timescale"、"default_nettype"……
    name: []const u8,
    args: []const u8,
    at: TextRef,
};

pub const Diag = struct { at: TextRef, message: []const u8 };

const Formal = struct { name: []const u8, default: ?[]const u8 };
const Macro = struct {
    name: []const u8,
    has_params: bool,
    formals: []const Formal,
    body: []const u8,
    def: TextRef,
};

const Cond = struct {
    parent_active: bool,
    active: bool,
    taken: bool,
    seen_else: bool,
    at: TextRef,
};

pub const Error = error{OutOfMemory};

/// 一个源文件预处理完的结果。
pub const Output = struct {
    pp: *const Preprocessor,
    text: []const u8,
    segments: []const Segment,

    /// 输出偏移 → 所在缓冲区位置
    pub fn locate(o: Output, out_off: u32) TextRef {
        const segs = o.segments;
        if (segs.len == 0) return .{ .buf = no_buf, .offset = 0 };
        var lo: usize = 0;
        var hi: usize = segs.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (segs[mid].out_start <= out_off) lo = mid else hi = mid;
        }
        const s = segs[lo];
        // 落在两段之间（或文件末尾）时，取该段末尾
        const d = @min(out_off -| s.out_start, s.out_end - s.out_start);
        return .{ .buf = s.buf, .offset = s.buf_offset + d };
    }

    /// 输出偏移 → token 的来源：文件位置（宏展开的话是最外层调用点）+ 最内层展开 id（0 = 不是宏展开）。
    pub fn origin(o: Output, out_off: u32) Origin {
        const r = o.locate(out_off);
        return o.pp.originOf(r);
    }
};

pub const Origin = struct {
    file: FileId,
    offset: u32,
    /// 0 = 直接来自文件；否则 = expansions 下标 + 1
    expansion: u32,
};

pub const Preprocessor = struct {
    a: std.mem.Allocator,
    cfg: Config,
    loader: Loader,
    include_dirs: []const []const u8,

    files: std.ArrayList(SourceFile) = .empty,
    bufs: std.ArrayList(Buffer) = .empty,
    expansions: std.ArrayList(Expansion) = .empty,
    macros: std.StringHashMapUnmanaged(Macro) = .empty,
    recorded: std.ArrayList(Recorded) = .empty,
    diags: std.ArrayList(Diag) = .empty,
    spans: std.ArrayList(FileSpan) = .empty,

    // 每次 processFile 的输出
    out: std.ArrayList(u8) = .empty,
    segments: std.ArrayList(Segment) = .empty,

    cond: std.ArrayList(Cond) = .empty,
    include_stack: std.ArrayList([]const u8) = .empty,
    active_macros: std.ArrayList([]const u8) = .empty,

    pub fn init(a: std.mem.Allocator, cfg: Config, loader: Loader, include_dirs: []const []const u8) Preprocessor {
        return .{ .a = a, .cfg = cfg, .loader = loader, .include_dirs = include_dirs };
    }

    /// -D NAME[=VALUE]
    pub fn defineFromCli(self: *Preprocessor, spec: []const u8) Error!void {
        const eq = std.mem.indexOfScalar(u8, spec, '=');
        const name = if (eq) |e| spec[0..e] else spec;
        const value = if (eq) |e| spec[e + 1 ..] else "";
        try self.macros.put(self.a, name, .{ .name = name, .has_params = false, .formals = &.{}, .body = value, .def = .{ .buf = no_buf, .offset = 0 } });
    }

    pub fn isDefined(self: *const Preprocessor, name: []const u8) bool {
        return self.macros.contains(name);
    }

    /// 预处理一个顶层文件。宏定义在多次调用之间保留（同一个编译单元）。
    pub fn processFile(self: *Preprocessor, path: []const u8) Error!?Output {
        self.out = .empty;
        self.segments = .empty;
        const text = self.loader.read(self.loader.ctx, self.a, path) orelse {
            try self.diags.append(self.a, .{ .at = .{ .buf = no_buf, .offset = 0 }, .message = try std.fmt.allocPrint(self.a, "cannot read file '{s}'", .{path}) });
            return null;
        };
        try self.processSource(path, text);
        return .{ .pp = self, .text = self.out.items, .segments = self.segments.items };
    }

    /// 同上，但源文本直接给出（测试用）。
    pub fn processText(self: *Preprocessor, path: []const u8, text: []const u8) Error!Output {
        self.out = .empty;
        self.segments = .empty;
        try self.processSource(path, text);
        return .{ .pp = self, .text = self.out.items, .segments = self.segments.items };
    }

    /// 不做任何预处理，原样通过（--no-pp），但仍登记文件以便诊断定位。
    pub fn passthrough(self: *Preprocessor, path: []const u8, text: []const u8) Error!Output {
        self.out = .empty;
        self.segments = .empty;
        const buf = try self.addFile(path, text);
        try self.emit(buf, 0, @intCast(text.len));
        try self.span(buf, 0, @intCast(text.len), .copied);
        return .{ .pp = self, .text = self.out.items, .segments = self.segments.items };
    }

    fn processSource(self: *Preprocessor, path: []const u8, text: []const u8) Error!void {
        const buf = try self.addFile(path, text);
        try self.include_stack.append(self.a, path);
        const depth = self.cond.items.len;
        try self.processBuf(buf);
        try self.checkCondBalance(depth, buf, @intCast(text.len));
        _ = self.include_stack.pop();
    }

    fn addFile(self: *Preprocessor, path: []const u8, text: []const u8) Error!BufId {
        var ls: std.ArrayList(u32) = .empty;
        try ls.append(self.a, 0);
        for (text, 0..) |c, i| if (c == '\n') try ls.append(self.a, @intCast(i + 1));
        try self.files.append(self.a, .{ .path = path, .text = text, .line_starts = ls.items });
        try self.bufs.append(self.a, .{ .text = text, .kind = .{ .file = @intCast(self.files.items.len - 1) } });
        return @intCast(self.bufs.items.len - 1);
    }

    // ───────────────────────── 位置解析与诊断 ─────────────────────────

    /// 一直沿调用点往外走，直到落在真实文件里。
    pub fn originOf(self: *const Preprocessor, r: TextRef) Origin {
        if (r.buf == no_buf) return .{ .file = 0, .offset = 0, .expansion = 0 };
        var cur = r;
        var innermost: u32 = 0;
        while (true) {
            switch (self.bufs.items[cur.buf].kind) {
                .file => |f| return .{ .file = f, .offset = cur.offset, .expansion = innermost },
                .expansion => |e| {
                    if (innermost == 0) innermost = e + 1;
                    cur = self.expansions.items[e].call;
                },
            }
        }
    }

    fn fileLoc(self: *const Preprocessor, w: *std.Io.Writer, f: FileId, off: u32) !void {
        const sf = self.files.items[f];
        const lc = sf.lineCol(off);
        try w.print("{s}:{d}:{d}", .{ sf.path, lc.line, lc.col });
    }

    /// 打印 "file:line:col"（宏展开时是最外层调用点）。
    pub fn writeLocation(self: *const Preprocessor, w: *std.Io.Writer, r: TextRef) !void {
        if (r.buf == no_buf) return w.writeAll("<command line>");
        const o = self.originOf(r);
        try self.fileLoc(w, o.file, o.offset);
    }

    /// 打印展开链：每一层 "note: in expansion of macro `X` (defined at f:l:c)"，由内向外。
    pub fn writeExpansionChain(self: *const Preprocessor, w: *std.Io.Writer, r: TextRef) !void {
        if (r.buf == no_buf) return;
        var cur = r;
        while (true) switch (self.bufs.items[cur.buf].kind) {
            .file => return,
            .expansion => |e| {
                const ex = self.expansions.items[e];
                try w.print("    note: in expansion of macro `{s}", .{ex.macro});
                if (ex.def.buf != no_buf) {
                    try w.writeAll(" (defined at ");
                    try self.writeLocation(w, ex.def);
                    try w.writeAll(")");
                } else try w.writeAll(" (defined on the command line)");
                try w.writeAll(", called at ");
                try self.writeLocation(w, ex.call);
                try w.writeAll("\n");
                cur = ex.call;
            },
        };
    }

    fn diag(self: *Preprocessor, at: TextRef, comptime fmt: []const u8, args: anytype) Error!void {
        try self.diags.append(self.a, .{ .at = at, .message = try std.fmt.allocPrint(self.a, fmt, args) });
    }

    // ───────────────────────── 输出 ─────────────────────────

    fn emitting(self: *const Preprocessor) bool {
        return self.cond.items.len == 0 or self.cond.items[self.cond.items.len - 1].active;
    }

    /// 把 buf[start..end) 原样拷到输出，并记录 segment。
    fn emit(self: *Preprocessor, buf: BufId, start: u32, end: u32) Error!void {
        if (end <= start) return;
        const text = self.bufs.items[buf].text;
        const out_start: u32 = @intCast(self.out.items.len);
        try self.out.appendSlice(self.a, text[start..end]);
        const out_end: u32 = @intCast(self.out.items.len);
        // 与上一段连续就合并
        if (self.segments.items.len > 0) {
            const last = &self.segments.items[self.segments.items.len - 1];
            if (last.buf == buf and last.out_end == out_start and last.buf_offset + (last.out_end - last.out_start) == start) {
                last.out_end = out_end;
                return;
            }
        }
        try self.segments.append(self.a, .{ .out_start = out_start, .out_end = out_end, .buf = buf, .buf_offset = start });
    }

    fn span(self: *Preprocessor, buf: BufId, start: u32, end: u32, kind: SpanKind) Error!void {
        if (end <= start) return;
        switch (self.bufs.items[buf].kind) {
            .file => |f| {
                if (self.spans.items.len > 0) {
                    const last = &self.spans.items[self.spans.items.len - 1];
                    if (last.file == f and last.kind == kind and last.end == start) {
                        last.end = end;
                        return;
                    }
                }
                try self.spans.append(self.a, .{ .file = f, .start = start, .end = end, .kind = kind });
            },
            .expansion => {},
        }
    }

    /// 普通文本 [start, end)：生效区域拷贝，否则跳过。
    fn flushText(self: *Preprocessor, buf: BufId, start: u32, end: u32) Error!void {
        if (self.emitting()) {
            try self.emit(buf, start, end);
            try self.span(buf, start, end, .copied);
        } else try self.span(buf, start, end, .inactive);
    }

    // ───────────────────────── 词法小工具（按 Config） ─────────────────────────

    fn isIdStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_';
    }
    fn isId(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
    }
    fn identEnd(text: []const u8, i: usize) usize {
        var j = i;
        while (j < text.len and isId(text[j])) j += 1;
        return j;
    }
    fn skipHSpace(text: []const u8, i: usize) usize {
        var j = i;
        while (j < text.len and (text[j] == ' ' or text[j] == '\t' or text[j] == '\r')) j += 1;
        return j;
    }
    fn skipSpace(text: []const u8, i: usize) usize {
        var j = i;
        while (j < text.len and std.ascii.isWhitespace(text[j])) j += 1;
        return j;
    }
    fn lineEnd(text: []const u8, i: usize) usize {
        var j = i;
        while (j < text.len and text[j] != '\n') j += 1;
        return j;
    }
    /// 从 i（引号处）跳过一个字符串字面量，返回结束位置（含右引号）。
    fn stringEnd(self: *const Preprocessor, text: []const u8, i: usize) usize {
        var j = i + 1;
        while (j < text.len) : (j += 1) {
            if (text[j] == '\\') {
                j += 1;
                continue;
            }
            if (text[j] == self.cfg.string_quote or text[j] == '\n') return j + 1;
        }
        return j;
    }
    /// 若 i 处是注释/字符串/转义标识符，返回它的结束位置；否则 null。
    fn skipOpaque(self: *const Preprocessor, text: []const u8, i: usize) ?usize {
        const rest = text[i..];
        if (std.mem.startsWith(u8, rest, self.cfg.line_comment)) return lineEnd(text, i);
        if (std.mem.startsWith(u8, rest, self.cfg.block_open)) {
            const e = std.mem.indexOfPos(u8, text, i + self.cfg.block_open.len, self.cfg.block_close) orelse return text.len;
            return e + self.cfg.block_close.len;
        }
        if (text[i] == self.cfg.string_quote) return self.stringEnd(text, i);
        if (self.cfg.escaped_ident) |ec| if (text[i] == ec) {
            var j = i + 1;
            while (j < text.len and !std.ascii.isWhitespace(text[j])) j += 1;
            return j;
        };
        return null;
    }

    // ───────────────────────── translate_off / translate_on ─────────────────────────

    /// 注释文本是否是 `// (pragma|synopsys|synthesis) <what>`（块注释同理）。
    fn isPragma(comment: []const u8, what: []const u8) bool {
        var t = comment;
        if (t.len >= 2) t = t[2..]; // 去掉 // 或 /*
        if (std.mem.endsWith(u8, t, "*/")) t = t[0 .. t.len - 2];
        var it = std.mem.tokenizeAny(u8, t, " \t\r\n");
        const prefix = it.next() orelse return false;
        if (!(std.mem.eql(u8, prefix, "pragma") or std.mem.eql(u8, prefix, "synopsys") or std.mem.eql(u8, prefix, "synthesis"))) return false;
        const word = it.next() orelse return false;
        return std.mem.eql(u8, word, what);
    }

    /// 从 from 开始找下一个 translate_on 注释，返回它的起始位置（找不到返回 text.len）。
    fn findPragma(self: *const Preprocessor, text: []const u8, from: usize, what: []const u8) usize {
        var j = from;
        while (j < text.len) {
            if (self.skipOpaque(text, j)) |e| {
                if (isPragma(text[j..e], what)) return j;
                j = e;
            } else j += 1;
        }
        return text.len;
    }

    // ───────────────────────── 主循环 ─────────────────────────

    fn processBuf(self: *Preprocessor, buf: BufId) Error!void {
        const text = self.bufs.items[buf].text;
        var i: usize = 0;
        var run: usize = 0; // 尚未输出的普通文本起点
        while (i < text.len) {
            if (self.skipOpaque(text, i)) |e| {
                if (self.cfg.honor_translate_off and self.emitting() and isPragma(text[i..e], "translate_off")) {
                    // 注释本身照常输出（它是 trivia），之后直到 translate_on 注释之前都跳过
                    try self.flushText(buf, @intCast(run), @intCast(e));
                    const on = self.findPragma(text, e, "translate_on");
                    try self.span(buf, @intCast(e), @intCast(on), .inactive);
                    if (on == text.len) try self.diag(.{ .buf = buf, .offset = @intCast(i) }, "translate_off without matching translate_on", .{});
                    i = on;
                    run = on;
                    continue;
                }
                i = e;
                continue;
            }
            if (text[i] != self.cfg.directive_char) {
                i += 1;
                continue;
            }
            const name_end = identEnd(text, i + 1);
            if (name_end == i + 1) {
                i += 1; // 孤立的反引号：留给词法器去报错
                continue;
            }
            try self.flushText(buf, @intCast(run), @intCast(i));
            const end = try self.directive(buf, i, text[i + 1 .. name_end], name_end);
            i = end;
            run = end;
        }
        try self.flushText(buf, @intCast(run), @intCast(text.len));
    }

    /// 处理 text[at] 处的 `name（name_end 是名字之后的位置），返回处理完之后的位置。
    fn directive(self: *Preprocessor, buf: BufId, at: usize, name: []const u8, name_end: usize) Error!usize {
        const text = self.bufs.items[buf].text;
        const ref: TextRef = .{ .buf = buf, .offset = @intCast(at) };
        const S = std.mem.eql;

        // 条件编译指令：不管当前区域是否生效都要处理（为了正确配对）
        if (S(u8, name, "ifdef") or S(u8, name, "ifndef") or S(u8, name, "elsif")) {
            const r = try self.condExpr(buf, name_end);
            const parent = self.emitting();
            if (S(u8, name, "elsif")) {
                if (self.cond.items.len == 0) {
                    try self.diag(ref, "`elsif without matching `ifdef", .{});
                } else {
                    const top = &self.cond.items[self.cond.items.len - 1];
                    if (top.seen_else) try self.diag(ref, "`elsif after `else", .{});
                    top.active = top.parent_active and !top.taken and r.value;
                    if (top.active) top.taken = true;
                }
            } else {
                const v = if (S(u8, name, "ifdef")) r.value else !r.value;
                try self.cond.append(self.a, .{ .parent_active = parent, .active = parent and v, .taken = v, .seen_else = false, .at = ref });
            }
            try self.span(buf, @intCast(at), @intCast(r.end), .directive);
            return r.end;
        }
        if (S(u8, name, "else") or S(u8, name, "endif")) {
            if (self.cond.items.len == 0) {
                try self.diag(ref, "`{s} without matching `ifdef", .{name});
            } else if (S(u8, name, "else")) {
                const top = &self.cond.items[self.cond.items.len - 1];
                if (top.seen_else) try self.diag(ref, "duplicate `else", .{});
                top.seen_else = true;
                top.active = top.parent_active and !top.taken;
                top.taken = true;
            } else _ = self.cond.pop();
            try self.span(buf, @intCast(at), @intCast(name_end), .directive);
            return name_end;
        }

        if (!self.emitting()) {
            // 不生效区域里的其它指令/宏调用：整体当作被跳过的文本（但 `define 要吃掉续行）
            var e = name_end;
            if (S(u8, name, "define")) e = defineEnd(text, name_end);
            try self.span(buf, @intCast(at), @intCast(e), .inactive);
            return e;
        }

        if (S(u8, name, "define")) {
            const e = try self.parseDefine(buf, name_end);
            try self.span(buf, @intCast(at), @intCast(e), .directive);
            return e;
        }
        if (S(u8, name, "undef")) {
            const s = skipHSpace(text, name_end);
            const e = identEnd(text, s);
            if (e == s) try self.diag(ref, "`undef requires a macro name", .{}) else _ = self.macros.remove(text[s..e]);
            try self.span(buf, @intCast(at), @intCast(e), .directive);
            return e;
        }
        if (S(u8, name, "undefineall")) {
            self.macros.clearRetainingCapacity();
            try self.span(buf, @intCast(at), @intCast(name_end), .directive);
            return name_end;
        }
        if (S(u8, name, "include")) return self.include(buf, at, name_end);
        if (S(u8, name, "__FILE__") or S(u8, name, "__LINE__")) {
            const o = self.originOf(ref);
            const sf = self.files.items[o.file];
            const val = if (S(u8, name, "__FILE__"))
                try std.fmt.allocPrint(self.a, "\"{s}\"", .{sf.path})
            else
                try std.fmt.allocPrint(self.a, "{d}", .{sf.lineCol(o.offset).line});
            try self.expandText(ref, name, .{ .buf = no_buf, .offset = 0 }, val);
            try self.span(buf, @intCast(at), @intCast(name_end), .macro_call);
            return name_end;
        }
        // 只记录、不影响解析的编译器指令
        const rest_of_line = [_][]const u8{ "timescale", "default_nettype", "pragma", "line", "begin_keywords", "unconnected_drive" };
        const no_args = [_][]const u8{ "resetall", "celldefine", "endcelldefine", "nounconnected_drive", "end_keywords" };
        for (rest_of_line) |d| if (S(u8, name, d)) {
            var e = lineEnd(text, name_end);
            // 行尾注释不算参数（但仍属于这条指令，不会进入输出）
            const line = text[name_end..e];
            const args_end = if (std.mem.indexOf(u8, line, self.cfg.line_comment)) |c| name_end + c else e;
            if (e > 0 and e <= text.len and e > name_end and text[e - 1] == '\r') e -= 1;
            try self.recorded.append(self.a, .{ .name = name, .args = std.mem.trim(u8, text[name_end..args_end], " \t\r"), .at = ref });
            try self.span(buf, @intCast(at), @intCast(e), .directive);
            return e;
        };
        for (no_args) |d| if (S(u8, name, d)) {
            try self.recorded.append(self.a, .{ .name = name, .args = "", .at = ref });
            if (S(u8, name, "resetall")) {
                // `resetall 把编译器指令恢复默认：这里只在记录里体现
            }
            try self.span(buf, @intCast(at), @intCast(name_end), .directive);
            return name_end;
        };

        // 宏调用
        const m = self.macros.get(name) orelse {
            try self.diag(ref, "undefined macro or unknown directive `{s}", .{name});
            try self.span(buf, @intCast(at), @intCast(name_end), .macro_call);
            return name_end;
        };
        var end = name_end;
        var actuals: []const []const u8 = &.{};
        if (m.has_params) {
            const p = skipSpace(text, name_end);
            if (p >= text.len or text[p] != '(') {
                try self.diag(ref, "macro `{s} requires arguments", .{name});
                try self.span(buf, @intCast(at), @intCast(name_end), .macro_call);
                return name_end;
            }
            const r = try self.parseActuals(text, p);
            if (r == null) {
                try self.diag(ref, "unterminated argument list for macro `{s}", .{name});
                try self.span(buf, @intCast(at), @intCast(text.len), .macro_call);
                return text.len;
            }
            actuals = r.?.args;
            end = r.?.end;
        }
        for (self.active_macros.items) |am| if (S(u8, am, name)) {
            try self.diag(ref, "recursive expansion of macro `{s}", .{name});
            try self.span(buf, @intCast(at), @intCast(end), .macro_call);
            return end;
        };
        if (self.active_macros.items.len >= self.cfg.max_expansion_depth) {
            try self.diag(ref, "macro expansion too deep", .{});
            return end;
        }
        const body = try self.substitute(m, actuals, ref);
        try self.active_macros.append(self.a, name);
        try self.expandText(ref, name, m.def, body);
        _ = self.active_macros.pop();
        try self.span(buf, @intCast(at), @intCast(end), .macro_call);
        return end;
    }

    /// 新建一个展开缓冲区并递归处理（重新扫描其中的宏调用和指令）。
    fn expandText(self: *Preprocessor, call: TextRef, name: []const u8, def: TextRef, text: []const u8) Error!void {
        try self.expansions.append(self.a, .{ .macro = name, .def = def, .call = call });
        try self.bufs.append(self.a, .{ .text = text, .kind = .{ .expansion = @intCast(self.expansions.items.len - 1) } });
        try self.processBuf(@intCast(self.bufs.items.len - 1));
    }

    // ───────────────────────── `define ─────────────────────────

    /// `define 的结束位置（处理 \ 续行），不含换行符。
    fn defineEnd(text: []const u8, from: usize) usize {
        var j = from;
        while (j < text.len) : (j += 1) {
            if (text[j] == '\\' and j + 1 < text.len and (text[j + 1] == '\n' or (text[j + 1] == '\r' and j + 2 < text.len and text[j + 2] == '\n'))) {
                j += if (text[j + 1] == '\r') 2 else 1;
                continue;
            }
            if (text[j] == '\n') return j;
        }
        return j;
    }

    fn parseDefine(self: *Preprocessor, buf: BufId, from: usize) Error!usize {
        const text = self.bufs.items[buf].text;
        const end = defineEnd(text, from);
        const s = skipHSpace(text, from);
        const ne = identEnd(text, s);
        if (ne == s) {
            try self.diag(.{ .buf = buf, .offset = @intCast(from) }, "`define requires a macro name", .{});
            return end;
        }
        const name = text[s..ne];
        var i = ne;
        var formals: std.ArrayList(Formal) = .empty;
        var has_params = false;
        // 形参表：左括号必须紧跟宏名（中间有空格就是宏体的一部分）
        if (i < end and text[i] == '(') {
            has_params = true;
            i += 1;
            while (true) {
                i = skipSpace(text, i);
                if (i < end and text[i] == ')') {
                    i += 1;
                    break;
                }
                const fs = i;
                const fe = identEnd(text, fs);
                if (fe == fs) {
                    try self.diag(.{ .buf = buf, .offset = @intCast(i) }, "bad formal argument list in `define {s}", .{name});
                    return end;
                }
                i = skipSpace(text, fe);
                var default: ?[]const u8 = null;
                if (i < end and text[i] == '=') {
                    // 默认值：到顶层的 ',' 或 ')' 为止
                    const ds = i + 1;
                    var depth: i32 = 0;
                    var j = ds;
                    while (j < end) : (j += 1) {
                        if (self.skipOpaque(text, j)) |e| {
                            j = e - 1;
                            continue;
                        }
                        const c = text[j];
                        if (c == '(' or c == '[' or c == '{') depth += 1;
                        if (c == ')' or c == ']' or c == '}') {
                            if (depth == 0) break;
                            depth -= 1;
                        }
                        if (c == ',' and depth == 0) break;
                    }
                    default = std.mem.trim(u8, text[ds..j], " \t\r\n");
                    i = j;
                }
                try formals.append(self.a, .{ .name = text[fs..fe], .default = default });
                i = skipSpace(text, i);
                if (i < end and text[i] == ',') {
                    i += 1;
                    continue;
                }
                if (i < end and text[i] == ')') {
                    i += 1;
                    break;
                }
                try self.diag(.{ .buf = buf, .offset = @intCast(i) }, "expected ',' or ')' in formal arguments of `define {s}", .{name});
                return end;
            }
        }
        // 宏体：去掉续行的反斜杠、去掉行注释（字符串外）
        var body: std.ArrayList(u8) = .empty;
        var j = i;
        while (j < end) {
            if (text[j] == '\\' and j + 1 < text.len and (text[j + 1] == '\n' or text[j + 1] == '\r')) {
                try body.append(self.a, '\n');
                j = lineEnd(text, j) + 1;
                continue;
            }
            if (std.mem.startsWith(u8, text[j..], self.cfg.line_comment)) {
                // 行注释吃到本行末尾，但续行仍然有效
                var k = j;
                while (k < end and text[k] != '\n') {
                    if (text[k] == '\\' and k + 1 < text.len and (text[k + 1] == '\n' or text[k + 1] == '\r')) break;
                    k += 1;
                }
                j = k;
                continue;
            }
            if (text[j] == self.cfg.string_quote and !(j > 0 and text[j - 1] == self.cfg.directive_char)) {
                const e = @min(self.stringEnd(text, j), end);
                try body.appendSlice(self.a, text[j..e]);
                j = e;
                continue;
            }
            try body.append(self.a, text[j]);
            j += 1;
        }
        const trimmed = std.mem.trim(u8, body.items, " \t\r\n");
        try self.macros.put(self.a, name, .{
            .name = name,
            .has_params = has_params,
            .formals = formals.items,
            .body = trimmed,
            .def = .{ .buf = buf, .offset = @intCast(s) },
        });
        return end;
    }

    /// 解析 ( a, b, c ) —— 返回去掉首尾空白的实参文本。
    fn parseActuals(self: *Preprocessor, text: []const u8, open: usize) Error!?struct { args: []const []const u8, end: usize } {
        var args: std.ArrayList([]const u8) = .empty;
        var depth: i32 = 0;
        var start = open + 1;
        var j = open + 1;
        while (j < text.len) {
            if (self.skipOpaque(text, j)) |e| {
                j = e;
                continue;
            }
            const c = text[j];
            if (c == '(' or c == '[' or c == '{') depth += 1;
            if (c == ')' or c == ']' or c == '}') {
                if (depth == 0 and c == ')') {
                    try args.append(self.a, std.mem.trim(u8, text[start..j], " \t\r\n"));
                    return .{ .args = args.items, .end = j + 1 };
                }
                depth -= 1;
            }
            if (c == ',' and depth == 0) {
                try args.append(self.a, std.mem.trim(u8, text[start..j], " \t\r\n"));
                start = j + 1;
            }
            j += 1;
        }
        return null;
    }

    /// 形参替换 + `` 粘贴 + `" 字符串化。普通字符串里不替换；`"…`" 里面替换。
    fn substitute(self: *Preprocessor, m: Macro, actuals_in: []const []const u8, call: TextRef) Error![]const u8 {
        // 补齐实参：空实参或缺失的实参用默认值
        var actuals = try self.a.alloc([]const u8, m.formals.len);
        if (actuals_in.len > m.formals.len and !(m.formals.len == 0 and actuals_in.len == 1 and actuals_in[0].len == 0))
            try self.diag(call, "too many arguments for macro `{s} (expected {d}, got {d})", .{ m.name, m.formals.len, actuals_in.len });
        for (m.formals, 0..) |f, k| {
            const given = if (k < actuals_in.len) actuals_in[k] else null;
            if (given != null and given.?.len > 0) {
                actuals[k] = given.?;
            } else if (f.default) |d| {
                actuals[k] = d;
            } else if (given != null) {
                actuals[k] = ""; // 显式给了空实参
            } else {
                try self.diag(call, "missing argument '{s}' for macro `{s}", .{ f.name, m.name });
                actuals[k] = "";
            }
        }
        const body = m.body;
        const dc = self.cfg.directive_char;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < body.len) {
            const c = body[i];
            if (c == dc and i + 1 < body.len) {
                const n = body[i + 1];
                if (n == dc) { // `` 粘贴：直接删掉
                    i += 2;
                    continue;
                }
                if (n == '"') { // `" → "
                    try out.append(self.a, '"');
                    i += 2;
                    continue;
                }
                if (n == '\\' and i + 3 < body.len and body[i + 2] == dc and body[i + 3] == '"') { // `\`" → \"
                    try out.appendSlice(self.a, "\\\"");
                    i += 4;
                    continue;
                }
                if (isIdStart(n)) { // `NAME：宏名，不替换
                    const e = identEnd(body, i + 1);
                    try out.appendSlice(self.a, body[i..e]);
                    i = e;
                    continue;
                }
            }
            if (c == self.cfg.string_quote) { // 普通字符串：原样
                const e = self.stringEnd(body, i);
                try out.appendSlice(self.a, body[i..e]);
                i = e;
                continue;
            }
            if (self.cfg.escaped_ident) |ec| if (c == ec) {
                var e = i + 1;
                while (e < body.len and !std.ascii.isWhitespace(body[e])) e += 1;
                try out.appendSlice(self.a, body[i..e]);
                i = e;
                continue;
            };
            if (isIdStart(c) and (i == 0 or !isId(body[i - 1]))) {
                const e = identEnd(body, i);
                const word = body[i..e];
                const repl: []const u8 = for (m.formals, 0..) |f, k| {
                    if (std.mem.eql(u8, f.name, word)) break actuals[k];
                } else word;
                try out.appendSlice(self.a, repl);
                i = e;
                continue;
            }
            try out.append(self.a, c);
            i += 1;
        }
        return out.items;
    }

    // ───────────────────────── `ifdef 表达式 ─────────────────────────

    /// `ifdef NAME 或 1800-2023 的 `ifdef ( A && (B || !C) )
    fn condExpr(self: *Preprocessor, buf: BufId, from: usize) Error!struct { value: bool, end: usize } {
        const text = self.bufs.items[buf].text;
        var i = skipHSpace(text, from);
        if (i < text.len and text[i] == '(') {
            var p: CondParser = .{ .pp = self, .text = text, .i = i };
            const v = p.primary();
            if (p.bad) try self.diag(.{ .buf = buf, .offset = @intCast(from) }, "malformed `ifdef expression", .{});
            return .{ .value = v, .end = p.i };
        }
        const e = identEnd(text, i);
        if (e == i) {
            try self.diag(.{ .buf = buf, .offset = @intCast(from) }, "expected macro name", .{});
            return .{ .value = false, .end = i };
        }
        i = e;
        return .{ .value = self.isDefined(text[from..e][skipHSpace(text, from) - from ..]), .end = i };
    }

    const CondParser = struct {
        pp: *Preprocessor,
        text: []const u8,
        i: usize,
        bad: bool = false,
        fn ws(p: *CondParser) void {
            p.i = skipSpace(p.text, p.i);
        }
        fn eat(p: *CondParser, s: []const u8) bool {
            p.ws();
            if (std.mem.startsWith(u8, p.text[p.i..], s)) {
                p.i += s.len;
                return true;
            }
            return false;
        }
        // impl := or ( ('->' | '<->') or )*
        fn expr(p: *CondParser) bool {
            var v = p.orE();
            while (true) {
                if (p.eat("->")) {
                    const r = p.orE();
                    v = !v or r;
                } else if (p.eat("<->")) {
                    const r = p.orE();
                    v = v == r;
                } else return v;
            }
        }
        fn orE(p: *CondParser) bool {
            var v = p.andE();
            while (p.eat("||")) {
                const r = p.andE();
                v = v or r;
            }
            return v;
        }
        fn andE(p: *CondParser) bool {
            var v = p.unary();
            while (p.eat("&&")) {
                const r = p.unary();
                v = v and r;
            }
            return v;
        }
        fn unary(p: *CondParser) bool {
            if (p.eat("!")) return !p.unary();
            return p.primary();
        }
        fn primary(p: *CondParser) bool {
            if (p.eat("(")) {
                const v = p.expr();
                if (!p.eat(")")) p.bad = true;
                return v;
            }
            p.ws();
            const e = identEnd(p.text, p.i);
            if (e == p.i) {
                p.bad = true;
                return false;
            }
            const name = p.text[p.i..e];
            p.i = e;
            return p.pp.isDefined(name);
        }
    };

    // ───────────────────────── `include ─────────────────────────

    fn include(self: *Preprocessor, buf: BufId, at: usize, name_end: usize) Error!usize {
        const text = self.bufs.items[buf].text;
        const ref: TextRef = .{ .buf = buf, .offset = @intCast(at) };
        const s = skipHSpace(text, name_end);
        var path: []const u8 = "";
        var e = s;
        if (s < text.len and (text[s] == '"' or text[s] == '<')) {
            const close: u8 = if (text[s] == '"') '"' else '>';
            const ce = std.mem.indexOfScalarPos(u8, text, s + 1, close) orelse lineEnd(text, s);
            path = text[s + 1 .. @min(ce, text.len)];
            e = @min(ce + 1, text.len);
        } else if (s < text.len and text[s] == self.cfg.directive_char) {
            // `include `MACRO：展开宏得到文件名
            const me = identEnd(text, s + 1);
            if (self.macros.get(text[s + 1 .. me])) |m| {
                const t = std.mem.trim(u8, m.body, " \t\"<>");
                path = t;
            } else try self.diag(ref, "undefined macro in `include", .{});
            e = me;
        } else {
            try self.diag(ref, "`include expects \"file\" or <file>", .{});
            try self.span(buf, @intCast(at), @intCast(lineEnd(text, s)), .directive);
            return lineEnd(text, s);
        }
        try self.span(buf, @intCast(at), @intCast(e), .directive);

        if (self.include_stack.items.len >= self.cfg.max_include_depth) {
            try self.diag(ref, "`include nested too deeply (limit {d})", .{self.cfg.max_include_depth});
            return e;
        }
        // 搜索顺序：当前文件所在目录、-I 目录（按顺序）、原样路径
        const cur_file = self.files.items[self.originOf(ref).file].path;
        const dir = std.fs.path.dirname(cur_file) orelse ".";
        var candidates: std.ArrayList([]const u8) = .empty;
        try candidates.append(self.a, try std.fs.path.join(self.a, &.{ dir, path }));
        for (self.include_dirs) |d| try candidates.append(self.a, try std.fs.path.join(self.a, &.{ d, path }));
        try candidates.append(self.a, path);
        for (candidates.items) |cand| {
            const norm = try std.fs.path.resolve(self.a, &.{cand});
            for (self.include_stack.items) |onstack| {
                const n2 = try std.fs.path.resolve(self.a, &.{onstack});
                if (std.mem.eql(u8, n2, norm)) {
                    var chain: std.ArrayList(u8) = .empty;
                    for (self.include_stack.items) |x| {
                        try chain.appendSlice(self.a, x);
                        try chain.appendSlice(self.a, " -> ");
                    }
                    try chain.appendSlice(self.a, cand);
                    try self.diag(ref, "`include cycle: {s}", .{chain.items});
                    return e;
                }
            }
            const content = self.loader.read(self.loader.ctx, self.a, cand) orelse continue;
            const fbuf = try self.addFile(cand, content);
            try self.include_stack.append(self.a, cand);
            const depth = self.cond.items.len;
            try self.processBuf(fbuf);
            try self.checkCondBalance(depth, fbuf, @intCast(content.len));
            _ = self.include_stack.pop();
            return e;
        }
        try self.diag(ref, "cannot find include file '{s}'", .{path});
        return e;
    }

    fn checkCondBalance(self: *Preprocessor, depth: usize, buf: BufId, len: u32) Error!void {
        while (self.cond.items.len > depth) {
            const c = self.cond.pop().?;
            try self.diag(c.at, "unterminated `ifdef (missing `endif before end of file)", .{});
        }
        _ = buf;
        _ = len;
    }

    // ───────────────────────── 自检 ─────────────────────────

    /// 每个源文件都被 FileSpan 首尾相接、完整覆盖（无损的另一半保证）。
    pub fn checkCoverage(self: *const Preprocessor) bool {
        for (self.files.items, 0..) |f, fid| {
            var pos: u32 = 0;
            // 同一文件的 span 可能被 include 打断成多段，但按出现顺序应首尾相接
            for (self.spans.items) |s| if (s.file == fid) {
                if (s.start != pos) return false;
                pos = s.end;
            };
            if (pos != f.text.len) return false;
        }
        return true;
    }
};

// ═════════════════════════════ 测试 ═════════════════════════════

const MemFs = struct {
    files: []const [2][]const u8,
    fn read(ctx: ?*anyopaque, a: std.mem.Allocator, path: []const u8) ?[]const u8 {
        _ = a;
        const self: *const MemFs = @ptrCast(@alignCast(ctx.?));
        for (self.files) |f| if (std.mem.eql(u8, f[0], path)) return f[1];
        return null;
    }
    fn loader(self: *const MemFs) Loader {
        return .{ .ctx = @constCast(self), .read = read };
    }
};

fn testPP(a: std.mem.Allocator, fs: *const MemFs) Preprocessor {
    return Preprocessor.init(a, .{}, fs.loader(), &.{"inc"});
}

test "define with args, defaults, rescanning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fs: MemFs = .{ .files = &.{} };
    var pp = testPP(arena.allocator(), &fs);
    const o = try pp.processText("t.sv",
        \\`define W 8
        \\`define ADD(a, b=1) ((a) + (b))
        \\`define TWICE(x) `ADD(x, x)
        \\x = `ADD(y); z = `ADD(y, 2); w = `TWICE(`W);
    );
    try std.testing.expectEqual(@as(usize, 0), pp.diags.items.len);
    try std.testing.expectEqualStrings("\n\n\nx = ((y) + (1)); z = ((y) + (2)); w = ((8) + (8));", o.text);
    try std.testing.expect(pp.checkCoverage());
}

test "token pasting, stringification, escaped quotes, line continuation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fs: MemFs = .{ .files = &.{} };
    var pp = testPP(arena.allocator(), &fs);
    const o = try pp.processText("t.sv",
        \\`define REG(n) reg_``n
        \\`define STR(x) `"x is `\`"x`\`"`"
        \\`define MULTI(a) a + \
        \\  a // comment is dropped
        \\`REG(q) `STR(foo) `MULTI(k)
    );
    try std.testing.expectEqual(@as(usize, 0), pp.diags.items.len);
    try std.testing.expectEqualStrings("\n\n\nreg_q \"foo is \\\"foo\\\"\" k + \n  k", o.text);
}

test "ifdef / ifndef / elsif / else / endif nesting and 1800-2023 expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fs: MemFs = .{ .files = &.{} };
    var pp = testPP(arena.allocator(), &fs);
    try pp.defineFromCli("A");
    try pp.defineFromCli("V=3");
    const o = try pp.processText("t.sv",
        \\`ifdef B b `elsif A a1 `ifndef C c `else nc `endif `else e `endif
        \\`ifdef (A && !B) ok1 `endif `ifdef (B || (A -> B)) bad `else ok2 `endif `V
    );
    try std.testing.expectEqual(@as(usize, 0), pp.diags.items.len);
    var toks = std.mem.tokenizeAny(u8, o.text, " \n");
    var got: std.ArrayList(u8) = .empty;
    while (toks.next()) |t| {
        try got.appendSlice(arena.allocator(), t);
        try got.append(arena.allocator(), ' ');
    }
    try std.testing.expectEqualStrings("a1 c ok1 ok2 3 ", got.items);
    try std.testing.expect(pp.checkCoverage());
}

test "include: search path, guards, cycle detection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fs: MemFs = .{ .files = &.{
        .{ "inc/defs.svh", "`ifndef DEFS\n`define DEFS\n`define WIDTH 16\nlocal\n`endif\n" },
        .{ "inc/a.svh", "`include \"b.svh\"\n" },
        .{ "inc/b.svh", "`include \"a.svh\"\n" },
    } };
    var pp = testPP(arena.allocator(), &fs);
    const o = try pp.processText("top.sv", "`include \"defs.svh\"\n`include \"defs.svh\"\nw=`WIDTH;");
    try std.testing.expectEqual(@as(usize, 0), pp.diags.items.len);
    try std.testing.expect(std.mem.endsWith(u8, o.text, "w=16;"));
    // 第二次 include 被 guard 挡住：只出现一次 "local"
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, o.text, "local"));
    try std.testing.expect(pp.checkCoverage());

    _ = try pp.processText("cyc.sv", "`include \"a.svh\"\n");
    try std.testing.expectEqual(@as(usize, 1), pp.diags.items.len);
    try std.testing.expect(std.mem.indexOf(u8, pp.diags.items[0].message, "`include cycle") != null);
}

test "recorded directives and source map back to file/line with expansion chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fs: MemFs = .{ .files = &.{} };
    var pp = testPP(a, &fs);
    const o = try pp.processText("t.sv",
        \\`timescale 1ns/1ps // unit
        \\`default_nettype none
        \\`define INNER(x) (x + bad)
        \\`define OUTER(y) `INNER(y)
        \\assign q = `OUTER(r);
        \\`__LINE__
    );
    try std.testing.expectEqual(@as(usize, 2), pp.recorded.items.len);
    try std.testing.expectEqualStrings("1ns/1ps", pp.recorded.items[0].args);
    try std.testing.expectEqualStrings("none", pp.recorded.items[1].args);
    // "bad" 来自两层展开：位置报在 t.sv:5 的调用点，展开链两层
    const off: u32 = @intCast(std.mem.indexOf(u8, o.text, "bad").?);
    const org = o.origin(off);
    try std.testing.expect(org.expansion != 0);
    try std.testing.expectEqual(@as(u32, 5), pp.files.items[org.file].lineCol(org.offset).line);
    var w: std.Io.Writer.Allocating = .init(a);
    try pp.writeExpansionChain(&w.writer, o.locate(off));
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "`INNER") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "`OUTER") != null);
    try std.testing.expect(std.mem.endsWith(u8, o.text, "6"));
}

test "translate_off / translate_on pragmas (on by default)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fs: MemFs = .{ .files = &.{} };
    var pp = Preprocessor.init(arena.allocator(), .{}, fs.loader(), &.{});
    const o = try pp.processText("t.sv", "a\n// pragma translate_off\ninitial $display(1);\n`define GONE 1\n/* synopsys translate_on */\nb");
    try std.testing.expectEqualStrings("a\n// pragma translate_off/* synopsys translate_on */\nb", o.text);
    try std.testing.expect(!pp.isDefined("GONE"));
    try std.testing.expect(pp.checkCoverage());
}

test "translate_off / translate_on pragmas (--no-translate-off keeps the text)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fs: MemFs = .{ .files = &.{} };
    var pp = Preprocessor.init(arena.allocator(), .{ .honor_translate_off = false }, fs.loader(), &.{});
    const o = try pp.processText("t.sv", "a\n// pragma translate_off\nx = 1;\n`define KEPT 1\n/* synopsys translate_on */\nb");
    // 被包住的代码保留下来；`define 指令照常被预处理器消费
    try std.testing.expect(std.mem.indexOf(u8, o.text, "x = 1;") != null);
    try std.testing.expect(pp.isDefined("KEPT"));
    try std.testing.expect(pp.checkCoverage());
}

test "errors: undefined macro, missing args, unterminated ifdef" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fs: MemFs = .{ .files = &.{} };
    var pp = testPP(arena.allocator(), &fs);
    _ = try pp.processText("t.sv", "`define F(a) a\n`NOPE `F\n`ifdef X\n");
    try std.testing.expectEqual(@as(usize, 3), pp.diags.items.len);
}
