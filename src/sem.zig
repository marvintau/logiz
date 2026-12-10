//! sem.zig — Lower a CST to a typed AST, then resolve names.
//!
//! `lower` records declarations and nested scopes (packages, modules, functions, generate
//! blocks, statements). `resolve` links `import` to packages in a `Library` and binds every
//! name in the type namespace or the value namespace. Parameter values are not evaluated and
//! generate is not unrolled.
//!
//! CST quirks this pass knows about:
//! - `DataType`, `ParamType`, `TypeBeforeName`, `PortType`, and `TfPortType` wrap the real type.
//! - `scoped_name` is inlined, so `NameExpr` / `NamedType` children are `Ident` and `::` tokens.
//! - Pratt nodes put the operator spine in field `op` (and `mid` for `?:`). `SelectExpr.op` is a
//!   `SelectSuffix`. Keyword casts use fields `type` and `value`; postfix casts use `operand` and `op`.
//! - `ModuleItem` / `PackageMember` / `Statement` are wrappers (attributes plus one body).
//! - Empty call or port arguments are dropped by the CST; a repeated comma is that hole.
//! - `Error` nodes are holes. Attributes are ignored.

const std = @import("std");
const cst_mod = @import("cst.zig");
const ast = @import("ast.zig");

const Cst = cst_mod.Cst;
const Child = cst_mod.Child;
const Allocator = std.mem.Allocator;

const SymId = ast.SymId;
const ExprId = ast.ExprId;
const TypeId = ast.TypeId;
const StmtId = ast.StmtId;
const ItemId = ast.ItemId;
const ScopeId = ast.ScopeId;
const ImportId = ast.ImportId;
const SymKind = ast.SymKind;
const Namespace = ast.Namespace;
const Ast = ast.Ast;
const Expr = ast.Expr;
const Type = ast.Type;
const Stmt = ast.Stmt;
const Item = ast.Item;
const CallArg = ast.CallArg;
const Dim = ast.Dim;
const PatternItem = ast.PatternItem;
const PortConn = ast.PortConn;
const HierInst = ast.HierInst;
const GenArm = ast.GenArm;
const CaseArm = ast.CaseArm;

pub const PkgRef = struct { unit: u32, sym: SymId };

pub const Library = struct {
    a: Allocator,
    units: []*Ast = &.{},
    pkgs: std.StringHashMapUnmanaged(PkgRef) = .empty,

    pub fn init(a: Allocator) Library {
        return .{ .a = a };
    }

    pub fn find(self: *const Library, name: []const u8) ?PkgRef {
        return self.pkgs.get(name);
    }
};

pub const Analysis = struct {
    units: []Ast,
    lib: Library,
    diags: []const ast.Diag,
};

/// Lower one CST. Names are not resolved yet; call `resolve` or `analyzeUnits`.
pub fn lower(a: Allocator, tree: *const Cst) !Ast {
    var out = try Ast.init(a);
    var b = B{ .a = a, .c = tree, .ast = &out };
    var top: std.ArrayList(ItemId) = .empty;
    defer top.deinit(a);
    for (tree.kids(tree.root)) |ch| {
        if (ch.is_token) continue;
        try lowerDescription(&b, ch.index, out.root, &top);
    }
    out.top = try out.dupe(ItemId, top.items);
    return out;
}

/// Bind names in `tree`. `lib` supplies packages declared in other units (and this one).
/// `a` must be the allocator that owns `tree` (one arena for the whole analysis).
pub fn resolve(a: Allocator, tree: *Ast, lib: *const Library) !void {
    var r = R{ .a = a, .ast = tree, .lib = lib };
    try r.linkImports();
    try r.resolveItems(tree.top, tree.root);
    try r.resolveAllSyms();
}

/// Lower every CST, register packages, then resolve. Missing packages become diagnostics;
/// this still returns the units.
pub fn analyzeUnits(a: Allocator, csts: []const *const Cst) !Analysis {
    const units = try a.alloc(Ast, csts.len);
    errdefer a.free(units);
    for (csts, 0..) |c, i| units[i] = try lower(a, c);

    var lib = Library.init(a);
    const ptrs = try a.alloc(*Ast, units.len);
    for (units, 0..) |*u, i| ptrs[i] = u;
    lib.units = ptrs;
    for (ptrs, 0..) |u, i| try registerPackages(u, @intCast(i), &lib);
    for (ptrs) |u| try resolve(a, u, &lib);

    var diags: std.ArrayList(ast.Diag) = .empty;
    for (units) |u| try diags.appendSlice(a, u.diags.items);
    return .{
        .units = units,
        .lib = lib,
        .diags = try diags.toOwnedSlice(a),
    };
}

fn registerPackages(tree: *Ast, unit: u32, lib: *Library) !void {
    for (tree.syms.items, 0..) |s, i| {
        if (s.kind != .package) continue;
        try lib.pkgs.put(lib.a, s.name, .{ .unit = unit, .sym = ast.idOf(SymId, i) });
    }
}

/// Names that were required to bind and did not, plus imports whose package (or specific
/// name) was not found. Assignment-pattern member keys are not counted.
pub fn unresolvedCount(tree: *const Ast) usize {
    var n: usize = 0;
    for (tree.exprs.items) |e| switch (e) {
        .name => |nm| if (nm.bind and nm.resolved == .none) {
            n += 1;
        },
        else => {},
    };
    for (tree.types.items) |t| switch (t) {
        .named => |nm| if (nm.bind and nm.resolved == .none) {
            n += 1;
        },
        else => {},
    };
    for (tree.imports.items) |im| {
        if (!im.linked) n += 1 else if (im.name != null and im.imported == .none) n += 1;
    }
    return n;
}

/// Symbol `sid` lives in `unit` (`local_unit` means `self`).
pub fn resolvedSymbol(lib: *const Library, self: *const Ast, unit: u32, sid: SymId) ?*const ast.Symbol {
    if (sid == .none) return null;
    const home = if (unit == ast.local_unit) self else blk: {
        if (unit >= lib.units.len) return null;
        break :blk lib.units[unit];
    };
    return home.sym(sid);
}

// ───────────────────────── lowering ─────────────────────────

const B = struct {
    a: Allocator,
    c: *const Cst,
    ast: *Ast,
    /// When false, a `NameExpr` is an assignment-pattern member key, not a binding.
    bind_names: bool = true,
};

const TyCarry = struct {
    ty: TypeId = .none,
    is_local: bool = false,
    is_type: bool = false,
    dir: ?[]const u8 = null,
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn kind(b: *const B, n: u32) []const u8 {
    return b.c.kindName(n);
}
fn is(b: *const B, n: u32, k: []const u8) bool {
    return eql(kind(b, n), k);
}
fn fieldOf(b: *const B, ch: Child) []const u8 {
    if (ch.field == 0) return "";
    return b.c.g.field_names[ch.field];
}
fn tokClass(b: *const B, tok: u32) []const u8 {
    return b.c.g.token_names[b.c.tokens[tok].kind];
}
fn isIdentTok(b: *const B, tok: u32) bool {
    return eql(tokClass(b, tok), "Ident");
}
fn isSysTok(b: *const B, tok: u32) bool {
    return eql(tokClass(b, tok), "SysIdent");
}

fn nodeField(b: *const B, n: u32, name: []const u8) ?u32 {
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (eql(fieldOf(b, ch), name)) return ch.index;
    }
    return null;
}
fn tokenField(b: *const B, n: u32, name: []const u8) ?u32 {
    for (b.c.kids(n)) |ch| {
        if (!ch.is_token) continue;
        if (eql(fieldOf(b, ch), name)) return ch.index;
    }
    return null;
}
fn tokenFieldText(b: *const B, n: u32, name: []const u8) ?[]const u8 {
    const t = tokenField(b, n, name) orelse return null;
    return b.c.tokenText(t);
}
fn hasText(b: *const B, n: u32, want: []const u8) bool {
    for (b.c.kids(n)) |ch| {
        if (ch.is_token and eql(b.c.tokenText(ch.index), want)) return true;
    }
    return false;
}
fn childKind(b: *const B, n: u32, k: []const u8) ?u32 {
    for (b.c.kids(n)) |ch| {
        if (!ch.is_token and is(b, ch.index, k)) return ch.index;
    }
    return null;
}
fn firstNode(b: *const B, n: u32) ?u32 {
    for (b.c.kids(n)) |ch| if (!ch.is_token) return ch.index;
    return null;
}

fn isTypeWrapper(k: []const u8) bool {
    return eql(k, "DataType") or eql(k, "ParamType") or eql(k, "TypeBeforeName") or
        eql(k, "PortType") or eql(k, "TfPortType");
}
fn isTypeKind(k: []const u8) bool {
    return isTypeWrapper(k) or eql(k, "IntegerVectorType") or eql(k, "IntegerAtomType") or
        eql(k, "StructUnionType") or eql(k, "EnumType") or eql(k, "NamedType") or
        eql(k, "ImplicitType") or eql(k, "ImplicitTypeNonempty") or eql(k, "KeywordType") or
        eql(k, "EnumBase") or eql(k, "FunctionReturn");
}
fn findTypeChild(b: *const B, n: u32) ?u32 {
    for (b.c.kids(n)) |ch| {
        if (!ch.is_token and isTypeKind(kind(b, ch.index))) return ch.index;
    }
    return null;
}

fn isExprKind(k: []const u8) bool {
    return eql(k, "NameExpr") or eql(k, "NumberLit") or eql(k, "StringLit") or
        eql(k, "SysNameExpr") or eql(k, "UnboundedExpr") or eql(k, "ParenExpr") or
        eql(k, "UnaryExpr") or eql(k, "BinaryExpr") or eql(k, "ConditionalExpr") or
        eql(k, "ImplicationExpr") or eql(k, "SelectExpr") or eql(k, "MemberExpr") or
        eql(k, "CallExpr") or eql(k, "CastExpr") or eql(k, "ConcatExpr") or
        eql(k, "ReplExpr") or eql(k, "StreamExpr") or eql(k, "AssignmentPattern") or
        eql(k, "TypedPatternExpr") or eql(k, "InsideExpr") or eql(k, "ExprArg") or
        eql(k, "ValueItem") or eql(k, "RangeItem") or eql(k, "LvalueRef") or
        eql(k, "LvalueConcat") or eql(k, "CallTarget");
}

fn isStmtKind(k: []const u8) bool {
    return eql(k, "Statement") or eql(k, "SeqBlock") or eql(k, "IfStmt") or eql(k, "CaseStmt") or
        eql(k, "ForStmt") or eql(k, "ForeachStmt") or eql(k, "RepeatStmt") or eql(k, "WhileStmt") or
        eql(k, "DoWhileStmt") or eql(k, "TimingStmt") or eql(k, "BreakStmt") or eql(k, "ContinueStmt") or
        eql(k, "ReturnStmt") or eql(k, "AssignStmt") or eql(k, "IncDecStmt") or eql(k, "CallStmt") or
        eql(k, "VoidCallStmt") or eql(k, "NullStmt") or eql(k, "ImmediateAssertion") or
        eql(k, "ConcurrentAssertion") or eql(k, "ForAssign") or eql(k, "StepAssign") or
        eql(k, "IncDecExpr");
}

fn nsFor(k: SymKind) Namespace {
    return switch (k) {
        .typedef, .type_param => .type_ns,
        else => .value_ns,
    };
}

fn declare(
    b: *B,
    scope: ScopeId,
    name: []const u8,
    sk: SymKind,
    node: u32,
    ty: TypeId,
    init: ExprId,
) !SymId {
    const sid = try b.ast.addSym(.{
        .name = name,
        .kind = sk,
        .scope = scope,
        .cst_node = node,
        .ty = ty,
        .init = init,
    });
    if (name.len > 0) try b.ast.bind(scope, nsFor(sk), name, sid);
    return sid;
}

fn patchUnpacked(b: *B, sid: SymId, dims: []const Dim, dir: ?[]const u8) void {
    const s = b.ast.symMut(sid) orelse return;
    s.unpacked = dims;
    if (dir) |d| s.dir = d;
}

fn openScope(b: *B, parent: ScopeId, owner: SymId) !ScopeId {
    return b.ast.addScope(parent, owner);
}

fn openUnit(b: *B, parent: ScopeId, name: []const u8, sk: SymKind, node: u32) !struct { sym: SymId, scope: ScopeId } {
    const sid = try b.ast.addSym(.{
        .name = name,
        .kind = sk,
        .scope = parent,
        .cst_node = node,
    });
    const sc = try openScope(b, parent, sid);
    if (b.ast.symMut(sid)) |s| s.child_scope = sc;
    return .{ .sym = sid, .scope = sc };
}

fn openNamed(
    b: *B,
    parent: ScopeId,
    name: []const u8,
    sk: SymKind,
    node: u32,
    ty: TypeId,
) !struct { sym: SymId, scope: ScopeId } {
    const sid = try declare(b, parent, name, sk, node, ty, .none);
    const sc = try openScope(b, parent, sid);
    if (b.ast.symMut(sid)) |s| s.child_scope = sc;
    return .{ .sym = sid, .scope = sc };
}

fn signOf(b: *const B, n: u32) ?[]const u8 {
    if (hasText(b, n, "signed")) return "signed";
    if (hasText(b, n, "unsigned")) return "unsigned";
    return null;
}
fn keywordOf(b: *const B, n: u32, kws: []const []const u8) ?[]const u8 {
    for (kws) |k| if (hasText(b, n, k)) return k;
    return null;
}
const vec_kws = [_][]const u8{ "logic", "bit", "reg" };
const atom_kws = [_][]const u8{ "byte", "shortint", "int", "longint", "integer" };
const net_kws = [_][]const u8{ "wire", "tri", "wand", "wor", "triand", "trior", "tri0", "tri1", "supply0", "supply1", "uwire" };

fn lowerDescription(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    if (is(b, n, "Error") or is(b, n, "AttributeInstance")) return;
    if (is(b, n, "ModuleDecl")) return appendUnit(b, n, scope, .module, out);
    if (is(b, n, "InterfaceDecl")) return appendUnit(b, n, scope, .interface, out);
    if (is(b, n, "PackageDecl")) return appendUnit(b, n, scope, .package, out);
    try lowerItem(b, n, scope, out);
}

fn appendUnit(b: *B, n: u32, parent: ScopeId, sk: SymKind, out: *std.ArrayList(ItemId)) !void {
    const id = try lowerUnit(b, n, parent, sk);
    try out.append(b.a, id);
}

fn lowerUnit(b: *B, n: u32, parent: ScopeId, sk: SymKind) !ItemId {
    const name = tokenFieldText(b, n, "name") orelse "";
    const opened = try openUnit(b, parent, name, sk, n);
    var params: std.ArrayList(ItemId) = .empty;
    defer params.deinit(b.a);
    var ports: std.ArrayList(ItemId) = .empty;
    defer ports.deinit(b.a);
    var items: std.ArrayList(ItemId) = .empty;
    defer items.deinit(b.a);
    var pcarry = TyCarry{};

    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        const cn = ch.index;
        if (is(b, cn, "Error") or is(b, cn, "AttributeInstance")) continue;
        if (is(b, cn, "PackageImportDecl")) {
            try lowerImportDecl(b, cn, opened.scope, &items);
        } else if (is(b, cn, "ParamPortList")) {
            try lowerParamPorts(b, cn, opened.scope, &pcarry, &params);
        } else if (is(b, cn, "PortList") or is(b, cn, "NonAnsiPortList")) {
            try lowerPortList(b, cn, opened.scope, &ports);
        } else if (is(b, cn, "ModuleItem") or is(b, cn, "PackageMember") or isItemKind(kind(b, cn))) {
            try lowerItem(b, cn, opened.scope, &items);
        }
    }

    const body = ast.UnitBody{
        .sym = opened.sym,
        .scope = opened.scope,
        .params = try b.ast.dupe(ItemId, params.items),
        .ports = try b.ast.dupe(ItemId, ports.items),
        .items = try b.ast.dupe(ItemId, items.items),
    };
    return switch (sk) {
        .package => b.ast.addItem(.{ .package = body }),
        .interface => b.ast.addItem(.{ .interface = body }),
        else => b.ast.addItem(.{ .module = body }),
    };
}

fn isItemKind(k: []const u8) bool {
    return eql(k, "VarDecl") or eql(k, "NetDecl") or eql(k, "TypedefDecl") or eql(k, "ForwardTypedef") or
        eql(k, "ParamDecl") or eql(k, "TypeParamDecl") or eql(k, "GenvarDecl") or eql(k, "PortDecl") or
        eql(k, "ContinuousAssign") or eql(k, "AlwaysConstruct") or eql(k, "PackageImportDecl") or
        eql(k, "PackageExportDecl") or eql(k, "FunctionDecl") or eql(k, "TaskDecl") or
        eql(k, "GenerateRegion") or eql(k, "LoopGenerate") or eql(k, "IfGenerate") or
        eql(k, "CaseGenerate") or eql(k, "ModuleInst") or eql(k, "ModportDecl") or
        eql(k, "PropertyDecl") or eql(k, "SequenceDecl") or eql(k, "AssertionItem") or
        eql(k, "ElabTask") or eql(k, "DefaultClocking") or eql(k, "DefaultDisable") or
        eql(k, "NullItem") or eql(k, "ConcurrentAssertion") or eql(k, "ModuleItem") or
        eql(k, "PackageMember");
}

fn unwrapItem(b: *const B, n: u32) u32 {
    if (!is(b, n, "ModuleItem") and !is(b, n, "PackageMember")) return n;
    var body: ?u32 = null;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (is(b, ch.index, "AttributeInstance")) continue;
        if (is(b, ch.index, "Error")) return ch.index;
        body = ch.index;
    }
    return body orelse n;
}

fn lowerItem(b: *B, n0: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) Allocator.Error!void {
    if (is(b, n0, "Error") or is(b, n0, "AttributeInstance")) return;
    const n = unwrapItem(b, n0);
    if (is(b, n, "Error") or is(b, n, "AttributeInstance")) return;
    const k = kind(b, n);
    if (eql(k, "VarDecl")) return lowerDataDecl(b, n, scope, false, out);
    if (eql(k, "NetDecl")) return lowerDataDecl(b, n, scope, true, out);
    if (eql(k, "TypedefDecl")) return lowerTypedef(b, n, scope, out);
    if (eql(k, "ForwardTypedef")) return lowerForwardTypedef(b, n, scope, out);
    if (eql(k, "ParamDecl")) return lowerParamDecl(b, n, scope, out);
    if (eql(k, "TypeParamDecl")) return lowerTypeParamDecl(b, n, scope, out);
    if (eql(k, "GenvarDecl")) return lowerGenvars(b, n, scope, out);
    if (eql(k, "PortDecl")) return lowerPortDecl(b, n, scope, out);
    if (eql(k, "ContinuousAssign")) return lowerContAssign(b, n, scope, out);
    if (eql(k, "AlwaysConstruct")) return lowerAlways(b, n, scope, out);
    if (eql(k, "PackageImportDecl")) return lowerImportDecl(b, n, scope, out);
    if (eql(k, "PackageExportDecl")) return lowerExportDecl(b, n, scope, out);
    if (eql(k, "FunctionDecl")) return lowerSubr(b, n, scope, true, out);
    if (eql(k, "TaskDecl")) return lowerSubr(b, n, scope, false, out);
    if (eql(k, "GenerateRegion")) return lowerGenRegion(b, n, scope, out);
    if (eql(k, "LoopGenerate")) return lowerLoopGen(b, n, scope, out);
    if (eql(k, "IfGenerate")) return lowerIfGen(b, n, scope, out);
    if (eql(k, "CaseGenerate")) return lowerCaseGen(b, n, scope, out);
    if (eql(k, "ModuleInst")) return lowerInst(b, n, scope, out);
    if (eql(k, "ModportDecl")) return lowerModport(b, n, scope, out);
    if (eql(k, "PropertyDecl")) return lowerProp(b, n, scope, true, out);
    if (eql(k, "SequenceDecl")) return lowerProp(b, n, scope, false, out);
    if (eql(k, "AssertionItem") or eql(k, "ConcurrentAssertion")) return lowerAssertItem(b, n, scope, out);
    if (eql(k, "ElabTask")) return lowerElab(b, n, scope, out);
    if (eql(k, "DefaultClocking") or eql(k, "DefaultDisable")) return lowerClocking(b, n, scope, out);
    if (eql(k, "NullItem")) {
        try out.append(b.a, try b.ast.addItem(.null_item));
        return;
    }
    try lowerUnknown(b, n, scope, out);
}

fn lowerUnknown(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    var exprs: std.ArrayList(ExprId) = .empty;
    defer exprs.deinit(b.a);
    var items: std.ArrayList(ItemId) = .empty;
    defer items.deinit(b.a);
    var stmts: std.ArrayList(StmtId) = .empty;
    defer stmts.deinit(b.a);
    try walkUnknown(b, n, scope, &items, &stmts, &exprs, true);
    const id = try b.ast.addItem(.{ .unknown = .{
        .kind = kind(b, n),
        .exprs = try b.ast.dupe(ExprId, exprs.items),
        .items = try b.ast.dupe(ItemId, items.items),
        .stmts = try b.ast.dupe(StmtId, stmts.items),
    } });
    try out.append(b.a, id);
}

fn walkUnknown(
    b: *B,
    n: u32,
    scope: ScopeId,
    items: *std.ArrayList(ItemId),
    stmts: *std.ArrayList(StmtId),
    exprs: *std.ArrayList(ExprId),
    skip_self: bool,
) !void {
    const start = if (skip_self) null else n;
    if (start) |s| {
        if (is(b, s, "Error") or is(b, s, "AttributeInstance")) return;
        const k = kind(b, s);
        if (isExprKind(k)) {
            try exprs.append(b.a, try lowerExpr(b, s, scope));
            return;
        }
        if (isStmtKind(k)) {
            try stmts.append(b.a, try lowerStmt(b, s, scope));
            return;
        }
        if (isItemKind(k)) {
            try lowerItem(b, s, scope, items);
            return;
        }
    }
    const node = start orelse n;
    for (b.c.kids(node)) |ch| {
        if (ch.is_token) continue;
        try walkUnknown(b, ch.index, scope, items, stmts, exprs, false);
    }
}

// ── parameters, ports, decls ──

fn lowerParamPorts(b: *B, n: u32, scope: ScopeId, carry: *TyCarry, out: *std.ArrayList(ItemId)) !void {
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (is(b, ch.index, "ValueParamPort")) {
            try lowerValueParamNode(b, ch.index, scope, carry, false, out);
        } else if (is(b, ch.index, "TypeParamPort")) {
            try lowerTypeAssignNodes(b, ch.index, scope, carry, out);
        } else if (is(b, ch.index, "ContinuedParamPort")) {
            try lowerValueParamNode(b, ch.index, scope, carry, true, out);
        }
    }
}

fn lowerParamDecl(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    var carry = TyCarry{ .is_local = hasText(b, n, "localparam") };
    if (findTypeChild(b, n)) |t| carry.ty = try lowerType(b, t, scope);
    var any = false;
    for (b.c.kids(n)) |ch| {
        if (!ch.is_token and is(b, ch.index, "ParamAssign")) {
            any = true;
            try lowerOneAssign(b, ch.index, scope, carry, n, out);
        }
    }
    if (!any) try lowerValueParamNode(b, n, scope, &carry, true, out);
}

fn lowerTypeParamDecl(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    var carry = TyCarry{ .is_local = hasText(b, n, "localparam"), .is_type = true };
    try lowerTypeAssignNodes(b, n, scope, &carry, out);
}

fn lowerValueParamNode(
    b: *B,
    n: u32,
    scope: ScopeId,
    carry: *TyCarry,
    continued: bool,
    out: *std.ArrayList(ItemId),
) !void {
    if (!continued) carry.is_local = hasText(b, n, "localparam");
    carry.is_type = false;
    if (findTypeChild(b, n)) |t| carry.ty = try lowerType(b, t, scope);
    if (childKind(b, n, "ParamAssign")) |an| {
        try lowerOneAssign(b, an, scope, carry.*, n, out);
    }
}

fn lowerOneAssign(
    b: *B,
    an: u32,
    scope: ScopeId,
    carry: TyCarry,
    cst_node: u32,
    out: *std.ArrayList(ItemId),
) !void {
    const name = tokenFieldText(b, an, "name") orelse return;
    const dims = try lowerUnpacked(b, an, scope);
    const init = if (nodeField(b, an, "value")) |v| try lowerExpr(b, v, scope) else ExprId.none;
    const sid = try declare(b, scope, name, .value_param, cst_node, carry.ty, init);
    patchUnpacked(b, sid, dims, null);
    try out.append(b.a, try b.ast.addItem(.{ .param = .{
        .sym = sid,
        .is_local = carry.is_local,
        .is_type = false,
    } }));
}

fn lowerTypeAssignNodes(b: *B, n: u32, scope: ScopeId, carry: *TyCarry, out: *std.ArrayList(ItemId)) !void {
    carry.is_type = true;
    if (!is(b, n, "TypeAssign")) carry.is_local = hasText(b, n, "localparam");
    var any = false;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "TypeAssign")) continue;
        any = true;
        try lowerOneTypeAssign(b, ch.index, scope, carry, n, out);
    }
    if (!any and is(b, n, "TypeAssign")) try lowerOneTypeAssign(b, n, scope, carry, n, out);
}

fn lowerOneTypeAssign(
    b: *B,
    an: u32,
    scope: ScopeId,
    carry: *TyCarry,
    cst_node: u32,
    out: *std.ArrayList(ItemId),
) !void {
    const name = tokenFieldText(b, an, "name") orelse return;
    const ty = if (nodeField(b, an, "value")) |v| try lowerType(b, v, scope) else TypeId.none;
    carry.ty = ty;
    const sid = try declare(b, scope, name, .type_param, cst_node, ty, .none);
    try out.append(b.a, try b.ast.addItem(.{ .param = .{
        .sym = sid,
        .is_local = carry.is_local,
        .is_type = true,
    } }));
}

fn lowerPortList(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    if (is(b, n, "NonAnsiPortList")) {
        for (b.c.kids(n)) |ch| {
            if (!ch.is_token or !isIdentTok(b, ch.index)) continue;
            const name = b.c.tokenText(ch.index);
            const sid = try declare(b, scope, name, .port, n, .none, .none);
            try out.append(b.a, try b.ast.addItem(.{ .port = .{ .sym = sid } }));
        }
        return;
    }
    var carry = TyCarry{};
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (is(b, ch.index, "AnsiPort")) {
            try lowerAnsi(b, ch.index, scope, &carry, out);
        } else if (is(b, ch.index, "InterfacePort")) {
            try lowerIfacePort(b, ch.index, scope, out);
        }
    }
}

fn lowerAnsi(b: *B, n: u32, scope: ScopeId, carry: *TyCarry, out: *std.ArrayList(ItemId)) !void {
    if (tokenFieldText(b, n, "dir")) |d| carry.dir = d;
    if (findTypeChild(b, n)) |t| carry.ty = try lowerType(b, t, scope);
    const name = tokenFieldText(b, n, "name") orelse return;
    const dims = try lowerUnpacked(b, n, scope);
    const init = if (nodeField(b, n, "default_value")) |v| try lowerExpr(b, v, scope) else ExprId.none;
    const sid = try declare(b, scope, name, .port, n, carry.ty, init);
    patchUnpacked(b, sid, dims, carry.dir);
    try out.append(b.a, try b.ast.addItem(.{ .port = .{ .sym = sid } }));
}

fn lowerIfacePort(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const name = tokenFieldText(b, n, "name") orelse return;
    const dims = try lowerUnpacked(b, n, scope);
    const sid = try declare(b, scope, name, .port, n, .none, .none);
    patchUnpacked(b, sid, dims, null);
    try out.append(b.a, try b.ast.addItem(.{ .port = .{ .sym = sid } }));
}

fn lowerPortDecl(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const dir = tokenFieldText(b, n, "dir");
    const ty = if (findTypeChild(b, n)) |t| try lowerType(b, t, scope) else TypeId.none;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "PortName")) continue;
        const pn = ch.index;
        const name = tokenFieldText(b, pn, "name") orelse continue;
        const dims = try lowerUnpacked(b, pn, scope);
        const init = if (nodeField(b, pn, "init")) |v| try lowerExpr(b, v, scope) else ExprId.none;
        const sid = try declare(b, scope, name, .port, pn, ty, init);
        patchUnpacked(b, sid, dims, dir);
        try out.append(b.a, try b.ast.addItem(.{ .port = .{ .sym = sid } }));
    }
}

fn lowerDataDecl(b: *B, n: u32, scope: ScopeId, net: bool, out: *std.ArrayList(ItemId)) !void {
    const ty = if (findTypeChild(b, n)) |t| try lowerType(b, t, scope) else TypeId.none;
    const net_kw: ?[]const u8 = if (net) keywordOf(b, n, &net_kws) else null;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "DeclAssign")) continue;
        const an = ch.index;
        const name = tokenFieldText(b, an, "name") orelse continue;
        const dims = try lowerUnpacked(b, an, scope);
        const init = if (nodeField(b, an, "init")) |v| try lowerExpr(b, v, scope) else ExprId.none;
        const sk: SymKind = if (net) .net else .var_;
        const sid = try declare(b, scope, name, sk, an, ty, init);
        patchUnpacked(b, sid, dims, net_kw);
        const id = if (net)
            try b.ast.addItem(.{ .net = .{ .sym = sid } })
        else
            try b.ast.addItem(.{ .var_ = .{ .sym = sid } });
        try out.append(b.a, id);
    }
}

fn lowerTypedef(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const tn = findTypeChild(b, n) orelse return;
    const ty = try lowerType(b, tn, scope);
    const name = tokenFieldText(b, n, "name") orelse return;
    const dims = try lowerUnpacked(b, n, scope);
    const sid = try declare(b, scope, name, .typedef, n, ty, .none);
    patchUnpacked(b, sid, dims, null);
    try out.append(b.a, try b.ast.addItem(.{ .typedef = .{ .sym = sid } }));
}

fn lowerForwardTypedef(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    var name: ?[]const u8 = null;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token and isIdentTok(b, ch.index)) name = b.c.tokenText(ch.index);
    }
    const nm = name orelse return;
    const sid = try declare(b, scope, nm, .typedef, n, .none, .none);
    try out.append(b.a, try b.ast.addItem(.{ .forward_typedef = .{ .sym = sid } }));
}

fn lowerGenvars(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    for (b.c.kids(n)) |ch| {
        if (!ch.is_token or !isIdentTok(b, ch.index)) continue;
        const sid = try declare(b, scope, b.c.tokenText(ch.index), .genvar, n, .none, .none);
        try out.append(b.a, try b.ast.addItem(.{ .genvar = .{ .sym = sid } }));
    }
}

fn lowerContAssign(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "AssignItem")) continue;
        const target = if (nodeField(b, ch.index, "target")) |t|
            try lowerLvalue(b, t, scope)
        else
            ExprId.none;
        const value = if (nodeField(b, ch.index, "value")) |v|
            try lowerExpr(b, v, scope)
        else
            ExprId.none;
        try out.append(b.a, try b.ast.addItem(.{ .assign = .{ .target = target, .value = value } }));
    }
}

fn lowerAlways(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    var kw: []const u8 = "always";
    for (b.c.kids(n)) |ch| {
        if (!ch.is_token) continue;
        const t = b.c.tokenText(ch.index);
        if (eql(t, "always_ff") or eql(t, "always_comb") or eql(t, "always_latch") or eql(t, "always"))
            kw = t;
    }
    const body = if (nodeField(b, n, "body")) |bn| try lowerStmt(b, bn, scope) else StmtId.none;
    try out.append(b.a, try b.ast.addItem(.{ .always = .{ .kw = kw, .body = body } }));
}

fn lowerImportDecl(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "ImportItem")) continue;
        const item = ch.index;
        const pkg = tokenFieldText(b, item, "pkg") orelse continue;
        const star = hasText(b, item, "*");
        const iname: ?[]const u8 = if (star) null else tokenFieldText(b, item, "name");
        const iid = try b.ast.addImport(scope, .{
            .pkg_name = pkg,
            .name = iname,
            .cst_node = item,
            .scope = scope,
        });
        try out.append(b.a, try b.ast.addItem(.{ .import_ = iid }));
    }
}

fn lowerExportDecl(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    _ = scope;
    var any = false;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "ImportItem")) continue;
        any = true;
        const item = ch.index;
        const pkg = tokenFieldText(b, item, "pkg") orelse continue;
        const star = hasText(b, item, "*");
        try out.append(b.a, try b.ast.addItem(.{ .export_ = .{
            .pkg_name = pkg,
            .name = if (star) null else tokenFieldText(b, item, "name"),
        } }));
    }
    if (!any) {
        try out.append(b.a, try b.ast.addItem(.{ .export_ = .{
            .pkg_name = "",
            .wildcard_all = true,
        } }));
    }
}

fn lowerSubr(b: *B, n: u32, scope: ScopeId, is_fn: bool, out: *std.ArrayList(ItemId)) !void {
    const name = tokenFieldText(b, n, "name") orelse return;
    const ret = if (is_fn and nodeField(b, n, "ret") != null)
        try lowerType(b, nodeField(b, n, "ret").?, scope)
    else
        TypeId.none;
    const sk: SymKind = if (is_fn) .function else .task;
    const opened = try openNamed(b, scope, name, sk, n, ret);
    var ports: std.ArrayList(ItemId) = .empty;
    defer ports.deinit(b.a);
    var decls: std.ArrayList(ItemId) = .empty;
    defer decls.deinit(b.a);
    var stmts: std.ArrayList(StmtId) = .empty;
    defer stmts.deinit(b.a);
    if (nodeField(b, n, "ports")) |p| try lowerTfPorts(b, p, opened.scope, &ports);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        const f = fieldOf(b, ch);
        if (eql(f, "decls")) {
            try lowerItem(b, ch.index, opened.scope, &decls);
        } else if (eql(f, "stmts") or is(b, ch.index, "Statement")) {
            try stmts.append(b.a, try lowerStmt(b, ch.index, opened.scope));
        }
    }
    const sub = ast.Subr{
        .sym = opened.sym,
        .scope = opened.scope,
        .ret = ret,
        .ports = try b.ast.dupe(ItemId, ports.items),
        .decls = try b.ast.dupe(ItemId, decls.items),
        .stmts = try b.ast.dupe(StmtId, stmts.items),
    };
    const id = if (is_fn)
        try b.ast.addItem(.{ .function = sub })
    else
        try b.ast.addItem(.{ .task = sub });
    try out.append(b.a, id);
}

fn lowerTfPorts(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    var carry = TyCarry{};
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "TfPort")) continue;
        const pn = ch.index;
        if (tokenFieldText(b, pn, "dir")) |d| carry.dir = d;
        if (findTypeChild(b, pn)) |t| carry.ty = try lowerType(b, t, scope);
        const name = tokenFieldText(b, pn, "name") orelse continue;
        const dims = try lowerUnpacked(b, pn, scope);
        const init = if (nodeField(b, pn, "default_value")) |v| try lowerExpr(b, v, scope) else ExprId.none;
        const sid = try declare(b, scope, name, .port, pn, carry.ty, init);
        patchUnpacked(b, sid, dims, carry.dir);
        try out.append(b.a, try b.ast.addItem(.{ .port = .{ .sym = sid } }));
    }
}

fn lowerInst(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const mod = tokenFieldText(b, n, "mod") orelse "";
    var params: []CallArg = &.{};
    if (nodeField(b, n, "params")) |p| params = try lowerArgList(b, p, scope);
    var hiers: std.ArrayList(HierInst) = .empty;
    defer hiers.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "HierInst")) continue;
        const hn = ch.index;
        const name = tokenFieldText(b, hn, "name") orelse continue;
        const dims = try lowerUnpacked(b, hn, scope);
        const conns = if (nodeField(b, hn, "conns")) |c| try lowerConns(b, c, scope) else &.{};
        const sid = try declare(b, scope, name, .instance, hn, .none, .none);
        patchUnpacked(b, sid, dims, null);
        try hiers.append(b.a, .{ .name = name, .sym = sid, .unpacked = dims, .conns = conns });
    }
    try out.append(b.a, try b.ast.addItem(.{ .inst = .{
        .mod_name = mod,
        .params = params,
        .hier = try b.ast.dupe(HierInst, hiers.items),
    } }));
}

fn lowerArgList(b: *B, n: u32, scope: ScopeId) ![]CallArg {
    var tmp: std.ArrayList(CallArg) = .empty;
    defer tmp.deinit(b.a);
    var prev_comma = false;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) {
            if (eql(b.c.tokenText(ch.index), ",")) {
                if (prev_comma) try tmp.append(b.a, .empty);
                prev_comma = true;
            }
            continue;
        }
        if (try lowerOneArg(b, ch.index, scope)) |arg| try tmp.append(b.a, arg);
        prev_comma = false;
    }
    return b.ast.dupe(CallArg, tmp.items);
}

fn lowerOneArg(b: *B, n: u32, scope: ScopeId) !?CallArg {
    if (is(b, n, "ExprArg")) {
        const inner = firstNode(b, n) orelse return .{ .expr = try b.ast.addExpr(.unresolved) };
        return .{ .expr = try lowerExpr(b, inner, scope) };
    }
    if (is(b, n, "TypeArg")) {
        const inner = findTypeChild(b, n) orelse firstNode(b, n) orelse return .{ .type_arg = try b.ast.addType(.error_) };
        return .{ .type_arg = try lowerType(b, inner, scope) };
    }
    if (is(b, n, "EmptyArg") or is(b, n, "EmptyConn")) return .empty;
    if (is(b, n, "NamedArg") or is(b, n, "NamedParamArg")) {
        const name = tokenFieldText(b, n, "name") orelse "";
        var value: ExprId = .none;
        var ty: TypeId = .none;
        if (childKind(b, n, "TypeArg")) |t| {
            const inner = findTypeChild(b, t) orelse t;
            ty = try lowerType(b, inner, scope);
        } else if (childKind(b, n, "ExprArg")) |e| {
            const inner = firstNode(b, e) orelse e;
            value = try lowerExpr(b, inner, scope);
        } else if (nodeField(b, n, "value")) |v| {
            value = try lowerExpr(b, v, scope);
        } else if (childKind(b, n, "PositionalParamArg")) |p| {
            if (try lowerOneArg(b, p, scope)) |a| return switch (a) {
                .expr => |e| .{ .named = .{ .name = name, .value = e } },
                .type_arg => |t| .{ .named = .{ .name = name, .ty = t } },
                else => .{ .named = .{ .name = name } },
            };
        }
        return .{ .named = .{ .name = name, .value = value, .ty = ty } };
    }
    if (is(b, n, "PositionalParamArg")) {
        for (b.c.kids(n)) |ch| {
            if (ch.is_token) continue;
            if (try lowerOneArg(b, ch.index, scope)) |a| return a;
        }
        return .empty;
    }
    return null;
}

fn lowerConns(b: *B, n: u32, scope: ScopeId) ![]PortConn {
    var tmp: std.ArrayList(PortConn) = .empty;
    defer tmp.deinit(b.a);
    var prev_comma = false;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) {
            if (eql(b.c.tokenText(ch.index), ",")) {
                if (prev_comma) try tmp.append(b.a, .empty);
                prev_comma = true;
            }
            continue;
        }
        const cn = ch.index;
        if (is(b, cn, "WildcardConn")) {
            try tmp.append(b.a, .wildcard);
        } else if (is(b, cn, "NamedConn")) {
            const name = tokenFieldText(b, cn, "name") orelse "";
            const value = if (nodeField(b, cn, "value")) |v| try lowerExpr(b, v, scope) else ExprId.none;
            try tmp.append(b.a, .{ .named = .{ .name = name, .value = value } });
        } else if (is(b, cn, "PositionalConn")) {
            const value = if (nodeField(b, cn, "value")) |v| try lowerExpr(b, v, scope) else ExprId.none;
            try tmp.append(b.a, .{ .positional = value });
        } else if (is(b, cn, "EmptyConn")) {
            try tmp.append(b.a, .empty);
        }
        prev_comma = false;
    }
    return b.ast.dupe(PortConn, tmp.items);
}

fn lowerModport(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "ModportItem")) continue;
        const name = tokenFieldText(b, ch.index, "name") orelse continue;
        const sid = try declare(b, scope, name, .modport, ch.index, .none, .none);
        try out.append(b.a, try b.ast.addItem(.{ .modport = .{ .sym = sid } }));
    }
}

fn lowerProp(b: *B, n: u32, scope: ScopeId, is_prop: bool, out: *std.ArrayList(ItemId)) !void {
    const name = tokenFieldText(b, n, "name") orelse return;
    const sk: SymKind = if (is_prop) .property else .sequence;
    const opened = try openNamed(b, scope, name, sk, n, .none);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (is(b, ch.index, "AssertionPort")) {
            const pn = ch.index;
            const pname = tokenFieldText(b, pn, "name") orelse continue;
            const ty = if (findTypeChild(b, pn)) |t| try lowerType(b, t, opened.scope) else TypeId.none;
            const init = if (nodeField(b, pn, "default_value")) |v| try lowerExpr(b, v, opened.scope) else ExprId.none;
            _ = try declare(b, opened.scope, pname, .var_, pn, ty, init);
        } else if (eql(fieldOf(b, ch), "decls")) {
            var sink: std.ArrayList(ItemId) = .empty;
            defer sink.deinit(b.a);
            try lowerItem(b, ch.index, opened.scope, &sink);
        }
    }
    var exprs: std.ArrayList(ExprId) = .empty;
    defer exprs.deinit(b.a);
    if (nodeField(b, n, "spec")) |s| try harvestExprs(b, s, opened.scope, &exprs);
    if (nodeField(b, n, "prop")) |p| try harvestExprs(b, p, opened.scope, &exprs);
    if (nodeField(b, n, "clock")) |c| try harvestExprs(b, c, opened.scope, &exprs);
    const es = try b.ast.dupe(ExprId, exprs.items);
    const id = if (is_prop)
        try b.ast.addItem(.{ .property = .{ .sym = opened.sym, .exprs = es } })
    else
        try b.ast.addItem(.{ .sequence = .{ .sym = opened.sym, .exprs = es } });
    try out.append(b.a, id);
}

fn lowerAssertItem(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const g = try gatherAssert(b, n, scope);
    try out.append(b.a, try b.ast.addItem(.{ .assertion = .{ .exprs = g.exprs, .stmts = g.stmts } }));
}

fn lowerElab(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const name = tokenFieldText(b, n, "task") orelse "$";
    const callee = try b.ast.addExpr(.{ .sys_name = name });
    const args: []CallArg = if (childKind(b, n, "CallArgs")) |c| try lowerArgList(b, c, scope) else &.{};
    try out.append(b.a, try b.ast.addItem(.{ .elab_task = .{ .callee = callee, .args = args } }));
}

fn lowerClocking(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    var exprs: std.ArrayList(ExprId) = .empty;
    defer exprs.deinit(b.a);
    if (nodeField(b, n, "cond")) |c| try exprs.append(b.a, try lowerExpr(b, c, scope));
    try harvestExprs(b, n, scope, &exprs);
    // The cond was harvested too; duplicates are harmless (each expr id is resolved once).
    try out.append(b.a, try b.ast.addItem(.{ .clocking = .{ .exprs = try b.ast.dupe(ExprId, exprs.items) } }));
}

// ── generate ──

const GenBody = struct { scope: ScopeId, items: []const ItemId };

fn lowerGenBlock(b: *B, n: u32, parent: ScopeId) !GenBody {
    if (!is(b, n, "GenerateBlock")) {
        var items: std.ArrayList(ItemId) = .empty;
        defer items.deinit(b.a);
        try lowerItem(b, n, parent, &items);
        return .{ .scope = parent, .items = try b.ast.dupe(ItemId, items.items) };
    }
    const began = hasText(b, n, "begin");
    const sc = if (began) try openScope(b, parent, .none) else parent;
    var items: std.ArrayList(ItemId) = .empty;
    defer items.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (is(b, ch.index, "Error")) continue;
        try lowerItem(b, ch.index, sc, &items);
    }
    return .{ .scope = sc, .items = try b.ast.dupe(ItemId, items.items) };
}

fn lowerGenRegion(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    var items: std.ArrayList(ItemId) = .empty;
    defer items.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or is(b, ch.index, "Error")) continue;
        if (eql(fieldOf(b, ch), "items") or is(b, ch.index, "ModuleItem") or isItemKind(kind(b, ch.index)))
            try lowerItem(b, ch.index, scope, &items);
    }
    try out.append(b.a, try b.ast.addItem(.{ .gen_region = .{ .items = try b.ast.dupe(ItemId, items.items) } }));
}

fn lowerLoopGen(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const loop_sc = try openScope(b, scope, .none);
    var index: SymId = .none;
    var init: ExprId = .none;
    if (nodeField(b, n, "init")) |inn| {
        const gname = tokenFieldText(b, inn, "name") orelse "";
        const val = if (nodeField(b, inn, "value")) |v| try lowerExpr(b, v, loop_sc) else ExprId.none;
        if (hasText(b, inn, "genvar") and gname.len > 0) {
            index = try declare(b, loop_sc, gname, .genvar, inn, .none, val);
            init = val;
        } else if (gname.len > 0) {
            const lhs = try nameExpr(b, &.{gname}, true);
            init = try b.ast.addExpr(.{ .binary = .{ .op = "=", .lhs = lhs, .rhs = val } });
        } else init = val;
    }
    const cond = if (nodeField(b, n, "cond")) |c| try lowerExpr(b, c, loop_sc) else ExprId.none;
    const step = if (nodeField(b, n, "step")) |s| try lowerGenStep(b, s, loop_sc) else StmtId.none;
    var body_scope = loop_sc;
    var body: []const ItemId = &.{};
    if (nodeField(b, n, "body")) |bn| {
        const g = try lowerGenBlock(b, bn, loop_sc);
        body_scope = g.scope;
        body = g.items;
    }
    try out.append(b.a, try b.ast.addItem(.{ .gen_for = .{
        .loop_scope = loop_sc,
        .index = index,
        .init = init,
        .cond = cond,
        .step = step,
        .body_scope = body_scope,
        .body = body,
    } }));
}

fn lowerGenStep(b: *B, n: u32, scope: ScopeId) !StmtId {
    const gname = tokenFieldText(b, n, "name") orelse "";
    const lhs = if (gname.len > 0) try nameExpr(b, &.{gname}, true) else ExprId.none;
    var op: []const u8 = "++";
    var prefix = false;
    var saw_name = false;
    var value: ExprId = .none;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) {
            const t = b.c.tokenText(ch.index);
            if (isIdentTok(b, ch.index)) {
                saw_name = true;
            } else if (eql(t, "++") or eql(t, "--")) {
                op = t;
                if (!saw_name) prefix = true;
            } else if (isAssignOp(t)) op = t;
        } else if (nodeField(b, n, "value") == ch.index or isExprKind(kind(b, ch.index))) {
            value = try lowerExpr(b, ch.index, scope);
        }
    }
    if (value != .none or isAssignOp(op)) {
        return b.ast.addStmt(.{ .assign = .{ .op = op, .target = lhs, .value = value } });
    }
    return b.ast.addStmt(.{ .inc_dec = .{ .op = op, .target = lhs, .prefix = prefix } });
}

fn isAssignOp(t: []const u8) bool {
    return eql(t, "=") or eql(t, "+=") or eql(t, "-=") or eql(t, "*=") or eql(t, "/=") or
        eql(t, "%=") or eql(t, "&=") or eql(t, "|=") or eql(t, "^=") or eql(t, "<<=") or
        eql(t, ">>=") or eql(t, "<<<=") or eql(t, ">>>=");
}

fn lowerIfGen(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const cond = if (nodeField(b, n, "cond")) |c| try lowerExpr(b, c, scope) else ExprId.none;
    var then_scope = scope;
    var then_items: []const ItemId = &.{};
    var else_scope: ScopeId = .none;
    var else_items: []const ItemId = &.{};
    if (nodeField(b, n, "then_block")) |bn| {
        const g = try lowerGenBlock(b, bn, scope);
        then_scope = g.scope;
        then_items = g.items;
    }
    if (nodeField(b, n, "else_block")) |bn| {
        const g = try lowerGenBlock(b, bn, scope);
        else_scope = g.scope;
        else_items = g.items;
    }
    try out.append(b.a, try b.ast.addItem(.{ .gen_if = .{
        .cond = cond,
        .then_scope = then_scope,
        .then_items = then_items,
        .else_scope = else_scope,
        .else_items = else_items,
    } }));
}

fn lowerCaseGen(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const subject = if (nodeField(b, n, "subject")) |s| try lowerExpr(b, s, scope) else ExprId.none;
    var arms: std.ArrayList(GenArm) = .empty;
    defer arms.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (!is(b, ch.index, "CaseGenItem") and !is(b, ch.index, "DefaultGenItem")) continue;
        var labels: std.ArrayList(ExprId) = .empty;
        defer labels.deinit(b.a);
        const is_def = is(b, ch.index, "DefaultGenItem") or hasText(b, ch.index, "default");
        for (b.c.kids(ch.index)) |kch| {
            if (kch.is_token) continue;
            if (is(b, kch.index, "GenerateBlock") or is(b, kch.index, "ModuleItem")) continue;
            if (eql(fieldOf(b, kch), "body")) continue;
            if (isExprKind(kind(b, kch.index)) or eql(fieldOf(b, kch), "labels"))
                try labels.append(b.a, try lowerExpr(b, kch.index, scope));
        }
        var arm_scope = scope;
        var arm_items: []const ItemId = &.{};
        if (nodeField(b, ch.index, "body")) |bn| {
            const g = try lowerGenBlock(b, bn, scope);
            arm_scope = g.scope;
            arm_items = g.items;
        }
        try arms.append(b.a, .{
            .labels = try b.ast.dupe(ExprId, labels.items),
            .is_default = is_def,
            .scope = arm_scope,
            .items = arm_items,
        });
    }
    try out.append(b.a, try b.ast.addItem(.{ .gen_case = .{
        .subject = subject,
        .arms = try b.ast.dupe(GenArm, arms.items),
    } }));
}

// ── types ──

fn lowerType(b: *B, n: u32, scope: ScopeId) Allocator.Error!TypeId {
    if (is(b, n, "Error")) return b.ast.addType(.error_);
    const k = kind(b, n);
    if (eql(k, "FunctionReturn")) {
        if (findTypeChild(b, n)) |c| return lowerType(b, c, scope);
        return b.ast.addType(.void);
    }
    if (eql(k, "KeywordType")) return lowerKeywordType(b, n, scope);
    if (eql(k, "EnumBase")) return lowerEnumBase(b, n, scope);
    if (isTypeWrapper(k)) {
        if (findTypeChild(b, n)) |c| if (c != n) return lowerType(b, c, scope);
        return b.ast.addType(.{ .implicit = .{} });
    }
    if (eql(k, "IntegerVectorType")) {
        return b.ast.addType(.{ .integer_vector = .{
            .kw = keywordOf(b, n, &vec_kws) orelse "logic",
            .signedness = signOf(b, n),
            .packed_dims = try lowerPacked(b, n, scope),
        } });
    }
    if (eql(k, "IntegerAtomType")) {
        return b.ast.addType(.{ .integer_atom = .{
            .kw = keywordOf(b, n, &atom_kws) orelse "int",
            .signedness = signOf(b, n),
        } });
    }
    if (eql(k, "NamedType")) {
        const segs = try identSegs(b, n);
        return b.ast.addType(.{ .named = .{
            .path = .{ .segments = segs },
            .packed_dims = try lowerPacked(b, n, scope),
        } });
    }
    if (eql(k, "StructUnionType")) return lowerStruct(b, n, scope);
    if (eql(k, "EnumType")) return lowerEnum(b, n, scope);
    if (eql(k, "ImplicitType") or eql(k, "ImplicitTypeNonempty")) {
        return b.ast.addType(.{ .implicit = .{
            .signedness = signOf(b, n),
            .packed_dims = try lowerPacked(b, n, scope),
        } });
    }
    if (findTypeChild(b, n)) |c| if (c != n) return lowerType(b, c, scope);
    return b.ast.addType(.error_);
}

fn lowerKeywordType(b: *B, n: u32, scope: ScopeId) !TypeId {
    if (keywordOf(b, n, &vec_kws)) |kw| {
        return b.ast.addType(.{ .integer_vector = .{
            .kw = kw,
            .signedness = signOf(b, n),
            .packed_dims = try lowerPacked(b, n, scope),
        } });
    }
    if (keywordOf(b, n, &atom_kws)) |kw| {
        return b.ast.addType(.{ .integer_atom = .{ .kw = kw, .signedness = signOf(b, n) } });
    }
    if (signOf(b, n)) |s| return b.ast.addType(.{ .implicit = .{ .signedness = s } });
    if (hasText(b, n, "const")) return b.ast.addType(.{ .integer_atom = .{ .kw = "const" } });
    return b.ast.addType(.{ .implicit = .{} });
}

fn lowerEnumBase(b: *B, n: u32, scope: ScopeId) !TypeId {
    const dims = try lowerPacked(b, n, scope);
    if (keywordOf(b, n, &vec_kws)) |kw| {
        return b.ast.addType(.{ .integer_vector = .{ .kw = kw, .signedness = signOf(b, n), .packed_dims = dims } });
    }
    if (keywordOf(b, n, &atom_kws)) |kw| {
        return b.ast.addType(.{ .integer_atom = .{ .kw = kw, .signedness = signOf(b, n) } });
    }
    var ident: ?[]const u8 = null;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token and isIdentTok(b, ch.index)) ident = b.c.tokenText(ch.index);
    }
    if (ident) |id| {
        const segs = try b.ast.dupe([]const u8, &.{id});
        return b.ast.addType(.{ .named = .{ .path = .{ .segments = segs }, .packed_dims = dims } });
    }
    return b.ast.addType(.{ .implicit = .{ .signedness = signOf(b, n), .packed_dims = dims } });
}

fn lowerStruct(b: *B, n: u32, scope: ScopeId) !TypeId {
    const kw: []const u8 = if (hasText(b, n, "union")) "union" else "struct";
    var members: std.ArrayList(ast.StructMember) = .empty;
    defer members.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "StructMember")) continue;
        const mn = ch.index;
        const mty = if (nodeField(b, mn, "mtype") orelse findTypeChild(b, mn)) |t|
            try lowerType(b, t, scope)
        else
            TypeId.none;
        for (b.c.kids(mn)) |dch| {
            if (dch.is_token or !is(b, dch.index, "DeclAssign")) continue;
            const name = tokenFieldText(b, dch.index, "name") orelse continue;
            const dims = try lowerUnpacked(b, dch.index, scope);
            try members.append(b.a, .{ .name = name, .ty = mty, .unpacked = dims });
        }
    }
    return b.ast.addType(.{ .struct_union = .{
        .kw = kw,
        .is_packed = hasText(b, n, "packed"),
        .signedness = signOf(b, n),
        .members = try b.ast.dupe(ast.StructMember, members.items),
        .packed_dims = try lowerPacked(b, n, scope),
    } });
}

fn lowerEnum(b: *B, n: u32, scope: ScopeId) !TypeId {
    const base = if (nodeField(b, n, "base")) |bn| try lowerType(b, bn, scope) else TypeId.none;
    var members: std.ArrayList(ast.EnumMember) = .empty;
    defer members.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "EnumMember")) continue;
        const en = ch.index;
        const name = tokenFieldText(b, en, "name") orelse continue;
        const value_n = nodeField(b, en, "value");
        const value = if (value_n) |v| try lowerExpr(b, v, scope) else ExprId.none;
        var extras: std.ArrayList(ExprId) = .empty;
        defer extras.deinit(b.a);
        for (b.c.kids(en)) |kch| {
            if (kch.is_token) continue;
            if (value_n != null and kch.index == value_n.?) continue;
            if (isExprKind(kind(b, kch.index))) try extras.append(b.a, try lowerExpr(b, kch.index, scope));
        }
        const width = if (extras.items.len == 0)
            ExprId.none
        else if (extras.items.len == 1)
            extras.items[0]
        else
            try b.ast.addExpr(.{ .concat = try b.ast.dupe(ExprId, extras.items) });
        const sid = try declare(b, scope, name, .enum_member, en, base, value);
        try members.append(b.a, .{ .name = name, .sym = sid, .value = value, .width = width });
    }
    return b.ast.addType(.{ .enum_ = .{
        .base = base,
        .members = try b.ast.dupe(ast.EnumMember, members.items),
        .packed_dims = try lowerPacked(b, n, scope),
    } });
}

fn lowerPacked(b: *B, n: u32, scope: ScopeId) ![]Dim {
    var tmp: std.ArrayList(Dim) = .empty;
    defer tmp.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (!ch.is_token and is(b, ch.index, "PackedDim"))
            try tmp.append(b.a, try lowerDim(b, ch.index, scope, true));
    }
    return b.ast.dupe(Dim, tmp.items);
}

fn lowerUnpacked(b: *B, n: u32, scope: ScopeId) ![]Dim {
    var tmp: std.ArrayList(Dim) = .empty;
    defer tmp.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (!ch.is_token and is(b, ch.index, "UnpackedDim"))
            try tmp.append(b.a, try lowerDim(b, ch.index, scope, false));
    }
    return b.ast.dupe(Dim, tmp.items);
}

fn lowerDim(b: *B, n: u32, scope: ScopeId, is_packed: bool) !Dim {
    if (is_packed) {
        const hi = if (nodeField(b, n, "hi")) |h| try lowerExpr(b, h, scope) else ExprId.none;
        const lo = if (nodeField(b, n, "lo")) |h| try lowerExpr(b, h, scope) else ExprId.none;
        return .{ .hi = hi, .lo = lo };
    }
    const hi_n = nodeField(b, n, "size_or_hi") orelse nodeField(b, n, "hi");
    const hi = if (hi_n) |h| try lowerExpr(b, h, scope) else ExprId.none;
    const lo = if (nodeField(b, n, "lo")) |h| try lowerExpr(b, h, scope) else ExprId.none;
    return .{ .hi = hi, .lo = lo };
}

fn identSegs(b: *B, n: u32) ![]const []const u8 {
    var tmp: std.ArrayList([]const u8) = .empty;
    defer tmp.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token and isIdentTok(b, ch.index)) try tmp.append(b.a, b.c.tokenText(ch.index));
    }
    return b.ast.dupe([]const u8, tmp.items);
}

fn nameExpr(b: *B, segs: []const []const u8, bind_name: bool) !ExprId {
    return b.ast.addExpr(.{ .name = .{
        .path = .{ .segments = try b.ast.dupe([]const u8, segs) },
        .bind = bind_name,
    } });
}

// ── expressions ──

fn lowerExpr(b: *B, n: u32, scope: ScopeId) Allocator.Error!ExprId {
    const k = kind(b, n);
    if (eql(k, "Error")) return b.ast.addExpr(.unresolved);
    if (eql(k, "ExprArg") or eql(k, "ValueItem")) {
        const inner = firstNode(b, n) orelse return b.ast.addExpr(.unresolved);
        return lowerExpr(b, inner, scope);
    }
    if (eql(k, "RangeItem")) return lowerRange(b, n, scope);
    if (eql(k, "NameExpr")) {
        return nameExpr(b, try identSegs(b, n), b.bind_names);
    }
    if (eql(k, "NumberLit")) return b.ast.addExpr(.{ .number = tokenSpell(b, n) });
    if (eql(k, "StringLit")) return b.ast.addExpr(.{ .string = tokenSpell(b, n) });
    if (eql(k, "SysNameExpr")) return b.ast.addExpr(.{ .sys_name = tokenSpell(b, n) });
    if (eql(k, "UnboundedExpr")) return b.ast.addExpr(.{ .number = "$" });
    if (eql(k, "ParenExpr")) {
        const inner = firstNode(b, n) orelse return b.ast.addExpr(.unresolved);
        return b.ast.addExpr(.{ .paren = try lowerExpr(b, inner, scope) });
    }
    if (eql(k, "UnaryExpr")) {
        const op = tokenFieldText(b, n, "op") orelse tokenSpell(b, n);
        const operand = if (nodeField(b, n, "operand")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        return b.ast.addExpr(.{ .unary = .{ .op = op, .operand = operand } });
    }
    if (eql(k, "BinaryExpr") or eql(k, "ImplicationExpr")) {
        const op = tokenFieldText(b, n, "op") orelse "?";
        const lhs = if (nodeField(b, n, "lhs")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        const rhs = if (nodeField(b, n, "rhs")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        return b.ast.addExpr(.{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
    }
    if (eql(k, "ConditionalExpr")) {
        const cnd = if (nodeField(b, n, "lhs")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        const th = if (nodeField(b, n, "mid")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        const el = if (nodeField(b, n, "rhs")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        return b.ast.addExpr(.{ .cond = .{ .cond = cnd, .then_e = th, .else_e = el } });
    }
    if (eql(k, "SelectExpr")) {
        const base = if (nodeField(b, n, "operand")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        if (childKind(b, n, "SelectSuffix")) |s| return applySelect(b, s, base, scope);
        return base;
    }
    if (eql(k, "MemberExpr")) {
        const base = if (nodeField(b, n, "operand")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        var mname: []const u8 = "";
        for (b.c.kids(n)) |ch| {
            if (ch.is_token and isIdentTok(b, ch.index)) mname = b.c.tokenText(ch.index);
        }
        return b.ast.addExpr(.{ .member = .{ .base = base, .name = mname } });
    }
    if (eql(k, "CallExpr")) {
        const callee = if (nodeField(b, n, "operand")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        const args: []CallArg = if (childKind(b, n, "CallArgs")) |c| try lowerArgList(b, c, scope) else &.{};
        return b.ast.addExpr(.{ .call = .{ .callee = callee, .args = args } });
    }
    if (eql(k, "CastExpr")) return lowerCast(b, n, scope);
    if (eql(k, "ConcatExpr")) {
        var xs: std.ArrayList(ExprId) = .empty;
        defer xs.deinit(b.a);
        for (b.c.kids(n)) |ch| if (!ch.is_token) try xs.append(b.a, try lowerExpr(b, ch.index, scope));
        return b.ast.addExpr(.{ .concat = try b.ast.dupe(ExprId, xs.items) });
    }
    if (eql(k, "ReplExpr")) return lowerRepl(b, n, scope);
    if (eql(k, "StreamExpr")) return lowerStream(b, n, scope);
    if (eql(k, "AssignmentPattern")) return lowerAssignPat(b, n, scope);
    if (eql(k, "TypedPatternExpr")) {
        const base = if (nodeField(b, n, "operand")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        const pat = childKind(b, n, "AssignmentPattern") orelse nodeField(b, n, "op");
        const items = if (pat) |p| try patternItems(b, p, scope) else &.{};
        return b.ast.addExpr(.{ .typed_pattern = .{ .base = base, .items = items } });
    }
    if (eql(k, "InsideExpr")) {
        const lhs = if (nodeField(b, n, "operand")) |o| try lowerExpr(b, o, scope) else ExprId.none;
        var xs: std.ArrayList(ExprId) = .empty;
        defer xs.deinit(b.a);
        for (b.c.kids(n)) |ch| {
            if (ch.is_token) continue;
            if (is(b, ch.index, "ValueItem") or is(b, ch.index, "RangeItem"))
                try xs.append(b.a, try lowerExpr(b, ch.index, scope));
        }
        return b.ast.addExpr(.{ .inside = .{ .lhs = lhs, .items = try b.ast.dupe(ExprId, xs.items) } });
    }
    if (eql(k, "LvalueRef") or eql(k, "LvalueConcat") or eql(k, "CallTarget"))
        return lowerLvalue(b, n, scope);
    return lowerFallback(b, n, scope);
}

fn tokenSpell(b: *const B, n: u32) []const u8 {
    for (b.c.kids(n)) |ch| if (ch.is_token) return b.c.tokenText(ch.index);
    return "";
}

fn lowerRange(b: *B, n: u32, scope: ScopeId) !ExprId {
    var xs: std.ArrayList(ExprId) = .empty;
    defer xs.deinit(b.a);
    for (b.c.kids(n)) |ch| if (!ch.is_token) try xs.append(b.a, try lowerExpr(b, ch.index, scope));
    if (xs.items.len >= 2) {
        return b.ast.addExpr(.{ .binary = .{ .op = ":", .lhs = xs.items[0], .rhs = xs.items[1] } });
    }
    if (xs.items.len == 1) return xs.items[0];
    return b.ast.addExpr(.unresolved);
}

fn lowerCast(b: *B, n: u32, scope: ScopeId) !ExprId {
    if (nodeField(b, n, "type")) |tn| {
        const ty = try lowerType(b, tn, scope);
        const value = if (nodeField(b, n, "value")) |v| try lowerExpr(b, v, scope) else ExprId.none;
        return b.ast.addExpr(.{ .cast = .{ .style = .type_cast, .type_part = ty, .value = value } });
    }
    const prefix_n = nodeField(b, n, "operand");
    const prefix = if (prefix_n) |p| try lowerExpr(b, p, scope) else ExprId.none;
    const value = if (nodeField(b, n, "op")) |v| try lowerExpr(b, v, scope) else ExprId.none;
    var style: ast.CastStyle = .unknown;
    if (prefix_n) |p| {
        if (is(b, p, "NumberLit")) style = .width_cast;
        if (!is(b, p, "NameExpr")) style = .width_cast;
    }
    return b.ast.addExpr(.{ .cast = .{ .style = style, .width = prefix, .value = value } });
}

fn lowerRepl(b: *B, n: u32, scope: ScopeId) !ExprId {
    var nodes: std.ArrayList(u32) = .empty;
    defer nodes.deinit(b.a);
    for (b.c.kids(n)) |ch| if (!ch.is_token) try nodes.append(b.a, ch.index);
    if (nodes.items.len == 0) return b.ast.addExpr(.unresolved);
    const count = try lowerExpr(b, nodes.items[0], scope);
    var elems: std.ArrayList(ExprId) = .empty;
    defer elems.deinit(b.a);
    for (nodes.items[1..]) |c| try elems.append(b.a, try lowerExpr(b, c, scope));
    return b.ast.addExpr(.{ .repl = .{ .count = count, .elems = try b.ast.dupe(ExprId, elems.items) } });
}

fn lowerStream(b: *B, n: u32, scope: ScopeId) !ExprId {
    var dir: []const u8 = ">>";
    if (tokenFieldText(b, n, "dir")) |d| dir = d else if (hasText(b, n, "<<")) dir = "<<";
    var slice: ExprId = .none;
    if (childKind(b, n, "StreamSlice")) |s| {
        if (firstNode(b, s)) |inner| slice = try lowerExpr(b, inner, scope);
    }
    var elems: std.ArrayList(ExprId) = .empty;
    defer elems.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or is(b, ch.index, "StreamSlice")) continue;
        try elems.append(b.a, try lowerExpr(b, ch.index, scope));
    }
    return b.ast.addExpr(.{ .stream = .{
        .dir = dir,
        .slice = slice,
        .elems = try b.ast.dupe(ExprId, elems.items),
    } });
}

fn lowerAssignPat(b: *B, n: u32, scope: ScopeId) !ExprId {
    if (childKind(b, n, "PatternKeyed") != null) {
        return b.ast.addExpr(.{ .pattern = try patternItems(b, n, scope) });
    }
    if (nodeField(b, n, "count")) |c| {
        const count = try lowerExpr(b, c, scope);
        var elems: std.ArrayList(ExprId) = .empty;
        defer elems.deinit(b.a);
        for (b.c.kids(n)) |ch| {
            if (ch.is_token or ch.index == c) continue;
            if (isExprKind(kind(b, ch.index))) try elems.append(b.a, try lowerExpr(b, ch.index, scope));
        }
        return b.ast.addExpr(.{ .repl = .{ .count = count, .elems = try b.ast.dupe(ExprId, elems.items) } });
    }
    return b.ast.addExpr(.{ .pattern = try patternItems(b, n, scope) });
}

fn patternItems(b: *B, n: u32, scope: ScopeId) ![]PatternItem {
    var tmp: std.ArrayList(PatternItem) = .empty;
    defer tmp.deinit(b.a);
    var any_keyed = false;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token or !is(b, ch.index, "PatternKeyed")) continue;
        any_keyed = true;
        try tmp.append(b.a, try lowerKeyed(b, ch.index, scope));
    }
    if (!any_keyed) {
        for (b.c.kids(n)) |ch| {
            if (ch.is_token) continue;
            if (!isExprKind(kind(b, ch.index))) continue;
            try tmp.append(b.a, .{ .value = try lowerExpr(b, ch.index, scope) });
        }
    }
    return b.ast.dupe(PatternItem, tmp.items);
}

fn lowerKeyed(b: *B, n: u32, scope: ScopeId) !PatternItem {
    var item = PatternItem{};
    if (nodeField(b, n, "value")) |v| item.value = try lowerExpr(b, v, scope);
    if (nodeField(b, n, "key")) |k| {
        if (hasText(b, k, "default")) {
            item.is_default = true;
            item.key_name = "default";
        } else if (childKind(b, k, "NameExpr")) |ne| {
            const saved = b.bind_names;
            b.bind_names = false;
            defer b.bind_names = saved;
            item.key_expr = try lowerExpr(b, ne, scope);
            const segs = try identSegs(b, ne);
            if (segs.len > 0) item.key_name = segs[0];
        } else if (firstNode(b, k)) |e| {
            item.key_expr = try lowerExpr(b, e, scope);
        } else {
            item.key_name = tokenSpell(b, k);
        }
    }
    return item;
}

fn lowerFallback(b: *B, n: u32, scope: ScopeId) !ExprId {
    var xs: std.ArrayList(ExprId) = .empty;
    defer xs.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (isExprKind(kind(b, ch.index))) {
            try xs.append(b.a, try lowerExpr(b, ch.index, scope));
        } else {
            try harvestExprs(b, ch.index, scope, &xs);
        }
    }
    if (xs.items.len == 0) return b.ast.addExpr(.unresolved);
    if (xs.items.len == 1) return xs.items[0];
    return b.ast.addExpr(.{ .concat = try b.ast.dupe(ExprId, xs.items) });
}

fn harvestExprs(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ExprId)) !void {
    if (is(b, n, "Error") or is(b, n, "AttributeInstance")) return;
    if (isExprKind(kind(b, n))) {
        try out.append(b.a, try lowerExpr(b, n, scope));
        return;
    }
    for (b.c.kids(n)) |ch| if (!ch.is_token) try harvestExprs(b, ch.index, scope, out);
}

fn applySelect(b: *B, n: u32, base: ExprId, scope: ScopeId) !ExprId {
    const index = if (nodeField(b, n, "index")) |i| try lowerExpr(b, i, scope) else ExprId.none;
    const lo_n = nodeField(b, n, "lo");
    const w_n = nodeField(b, n, "width");
    const second = if (lo_n) |i| try lowerExpr(b, i, scope) else if (w_n) |i| try lowerExpr(b, i, scope) else ExprId.none;
    const sk: ast.SelectKind = if (lo_n != null)
        .range
    else if (w_n != null and hasText(b, n, "-:"))
        .minus
    else if (w_n != null)
        .plus
    else
        .index;
    return b.ast.addExpr(.{ .select = .{ .base = base, .index = index, .lo = second, .kind = sk } });
}

fn lowerLvalue(b: *B, n: u32, scope: ScopeId) !ExprId {
    if (is(b, n, "LvalueConcat")) {
        var xs: std.ArrayList(ExprId) = .empty;
        defer xs.deinit(b.a);
        for (b.c.kids(n)) |ch| if (!ch.is_token) try xs.append(b.a, try lowerLvalue(b, ch.index, scope));
        return b.ast.addExpr(.{ .concat = try b.ast.dupe(ExprId, xs.items) });
    }
    if (!is(b, n, "LvalueRef") and !is(b, n, "CallTarget")) {
        if (isExprKind(kind(b, n))) return lowerExpr(b, n, scope);
        return b.ast.addExpr(.unresolved);
    }
    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(b.a);
    var cur: ExprId = .none;
    var pending_dot = false;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) {
            const t = b.c.tokenText(ch.index);
            if (isSysTok(b, ch.index)) {
                cur = try b.ast.addExpr(.{ .sys_name = t });
            } else if (eql(t, ".")) {
                if (cur == .none) cur = try flushSegs(b, &segs);
                pending_dot = true;
            } else if (eql(t, "::")) {
                continue;
            } else if (isIdentTok(b, ch.index)) {
                if (pending_dot) {
                    if (cur == .none) cur = try flushSegs(b, &segs);
                    cur = try b.ast.addExpr(.{ .member = .{ .base = cur, .name = t } });
                    pending_dot = false;
                } else if (cur == .none) {
                    try segs.append(b.a, t);
                }
            }
        } else if (is(b, ch.index, "SelectSuffix")) {
            if (cur == .none) cur = try flushSegs(b, &segs);
            cur = try applySelect(b, ch.index, cur, scope);
        }
    }
    if (cur == .none) cur = try flushSegs(b, &segs);
    if (cur == .none) return b.ast.addExpr(.unresolved);
    return cur;
}

fn flushSegs(b: *B, segs: *std.ArrayList([]const u8)) !ExprId {
    if (segs.items.len == 0) return .none;
    const id = try nameExpr(b, segs.items, true);
    segs.clearRetainingCapacity();
    return id;
}

// ── statements ──

fn unwrapStmt(b: *const B, n: u32) u32 {
    if (!is(b, n, "Statement")) return n;
    var body: ?u32 = null;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (is(b, ch.index, "AttributeInstance")) continue;
        body = ch.index;
    }
    return body orelse n;
}

fn lowerStmt(b: *B, n0: u32, scope: ScopeId) Allocator.Error!StmtId {
    if (is(b, n0, "Error")) return b.ast.addStmt(.unknown);
    const n = unwrapStmt(b, n0);
    const k = kind(b, n);
    if (eql(k, "SeqBlock")) return lowerBlock(b, n, scope);
    if (eql(k, "IfStmt")) {
        const qual = tokenFieldText(b, n, "qual");
        const cond = if (nodeField(b, n, "cond")) |c| try lowerExpr(b, c, scope) else ExprId.none;
        const th = if (nodeField(b, n, "then_stmt")) |s| try lowerStmt(b, s, scope) else StmtId.none;
        const el = if (nodeField(b, n, "else_stmt")) |s| try lowerStmt(b, s, scope) else StmtId.none;
        return b.ast.addStmt(.{ .if_ = .{ .qual = qual, .cond = cond, .then_s = th, .else_s = el } });
    }
    if (eql(k, "CaseStmt")) return lowerCase(b, n, scope);
    if (eql(k, "ForStmt")) return lowerFor(b, n, scope);
    if (eql(k, "ForeachStmt")) return lowerForeach(b, n, scope);
    if (eql(k, "RepeatStmt")) {
        const count = if (nodeField(b, n, "count")) |c| try lowerExpr(b, c, scope) else ExprId.none;
        const body = if (nodeField(b, n, "body")) |s| try lowerStmt(b, s, scope) else StmtId.none;
        return b.ast.addStmt(.{ .repeat = .{ .count = count, .body = body } });
    }
    if (eql(k, "WhileStmt")) {
        const cond = if (nodeField(b, n, "cond")) |c| try lowerExpr(b, c, scope) else ExprId.none;
        const body = if (nodeField(b, n, "body")) |s| try lowerStmt(b, s, scope) else StmtId.none;
        return b.ast.addStmt(.{ .while_ = .{ .cond = cond, .body = body } });
    }
    if (eql(k, "DoWhileStmt")) {
        const body = if (nodeField(b, n, "body")) |s| try lowerStmt(b, s, scope) else StmtId.none;
        const cond = if (nodeField(b, n, "cond")) |c| try lowerExpr(b, c, scope) else ExprId.none;
        return b.ast.addStmt(.{ .do_while = .{ .body = body, .cond = cond } });
    }
    if (eql(k, "TimingStmt")) return lowerTiming(b, n, scope);
    if (eql(k, "BreakStmt")) return b.ast.addStmt(.break_);
    if (eql(k, "ContinueStmt")) return b.ast.addStmt(.continue_);
    if (eql(k, "ReturnStmt")) {
        const v = if (nodeField(b, n, "value")) |e| try lowerExpr(b, e, scope) else ExprId.none;
        return b.ast.addStmt(.{ .return_ = v });
    }
    if (eql(k, "AssignStmt") or eql(k, "ForAssign") or eql(k, "StepAssign"))
        return lowerAssignStmt(b, n, scope);
    if (eql(k, "IncDecStmt") or eql(k, "IncDecExpr")) return lowerIncStmt(b, n, scope);
    if (eql(k, "CallStmt")) {
        const callee = if (nodeField(b, n, "callee")) |c| try lowerLvalue(b, c, scope) else ExprId.none;
        const args: []CallArg = if (childKind(b, n, "CallArgs")) |c| try lowerArgList(b, c, scope) else &.{};
        return b.ast.addStmt(.{ .call = .{ .callee = callee, .args = args } });
    }
    if (eql(k, "VoidCallStmt")) {
        const v = if (nodeField(b, n, "value")) |e| try lowerExpr(b, e, scope) else ExprId.none;
        return b.ast.addStmt(.{ .void_call = v });
    }
    if (eql(k, "NullStmt")) return b.ast.addStmt(.null_);
    if (eql(k, "ImmediateAssertion") or eql(k, "ConcurrentAssertion")) {
        const g = try gatherAssert(b, n, scope);
        return b.ast.addStmt(.{ .assertion = .{ .exprs = g.exprs, .stmts = g.stmts } });
    }
    if (isExprKind(k)) return b.ast.addStmt(.unknown);
    return b.ast.addStmt(.unknown);
}

fn lowerBlock(b: *B, n: u32, parent: ScopeId) !StmtId {
    const sc = try openScope(b, parent, .none);
    var stmts: std.ArrayList(StmtId) = .empty;
    defer stmts.deinit(b.a);
    var sink: std.ArrayList(ItemId) = .empty;
    defer sink.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        const f = fieldOf(b, ch);
        if (eql(f, "decls") or isItemKind(kind(b, ch.index))) {
            try lowerItem(b, ch.index, sc, &sink);
        } else if (eql(f, "stmts") or is(b, ch.index, "Statement") or isStmtKind(kind(b, ch.index))) {
            try stmts.append(b.a, try lowerStmt(b, ch.index, sc));
        }
    }
    return b.ast.addStmt(.{ .block = .{ .scope = sc, .stmts = try b.ast.dupe(StmtId, stmts.items) } });
}

fn lowerCase(b: *B, n: u32, scope: ScopeId) !StmtId {
    const kw = tokenFieldText(b, n, "kw") orelse "case";
    const qual = tokenFieldText(b, n, "qual");
    const subject = if (nodeField(b, n, "subject")) |s| try lowerExpr(b, s, scope) else ExprId.none;
    var arms: std.ArrayList(CaseArm) = .empty;
    defer arms.deinit(b.a);
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (!is(b, ch.index, "CaseItem") and !is(b, ch.index, "DefaultItem")) continue;
        var labels: std.ArrayList(ExprId) = .empty;
        defer labels.deinit(b.a);
        const is_def = is(b, ch.index, "DefaultItem");
        for (b.c.kids(ch.index)) |kch| {
            if (kch.is_token) continue;
            if (eql(fieldOf(b, kch), "body")) continue;
            if (is(b, kch.index, "Statement")) continue;
            if (is(b, kch.index, "ValueItem") or is(b, kch.index, "RangeItem") or isExprKind(kind(b, kch.index)))
                try labels.append(b.a, try lowerExpr(b, kch.index, scope));
        }
        const body = if (nodeField(b, ch.index, "body")) |s| try lowerStmt(b, s, scope) else StmtId.none;
        try arms.append(b.a, .{
            .labels = try b.ast.dupe(ExprId, labels.items),
            .is_default = is_def,
            .body = body,
        });
    }
    return b.ast.addStmt(.{ .case_ = .{
        .qual = qual,
        .kw = kw,
        .subject = subject,
        .inside = tokenField(b, n, "inside") != null or hasText(b, n, "inside"),
        .items = try b.ast.dupe(CaseArm, arms.items),
    } });
}

fn lowerFor(b: *B, n: u32, scope: ScopeId) !StmtId {
    const sc = try openScope(b, scope, .none);
    var decls: std.ArrayList(ItemId) = .empty;
    defer decls.deinit(b.a);
    var inits: std.ArrayList(StmtId) = .empty;
    defer inits.deinit(b.a);
    if (nodeField(b, n, "init")) |inn| {
        for (b.c.kids(inn)) |ch| {
            if (ch.is_token) continue;
            if (is(b, ch.index, "ForVarDecl")) {
                try lowerForVar(b, ch.index, sc, &decls);
            } else if (is(b, ch.index, "ForAssign") or is(b, ch.index, "AssignStmt")) {
                try inits.append(b.a, try lowerAssignStmt(b, ch.index, sc));
            }
        }
    }
    const cond = if (nodeField(b, n, "cond")) |c| try lowerExpr(b, c, sc) else ExprId.none;
    var steps: std.ArrayList(StmtId) = .empty;
    defer steps.deinit(b.a);
    if (nodeField(b, n, "step")) |sn| {
        for (b.c.kids(sn)) |ch| {
            if (ch.is_token) continue;
            if (is(b, ch.index, "IncDecExpr") or is(b, ch.index, "IncDecStmt")) {
                try steps.append(b.a, try lowerIncStmt(b, ch.index, sc));
            } else if (is(b, ch.index, "StepAssign") or is(b, ch.index, "ForAssign") or is(b, ch.index, "AssignStmt")) {
                try steps.append(b.a, try lowerAssignStmt(b, ch.index, sc));
            }
        }
    }
    const body = if (nodeField(b, n, "body")) |s| try lowerStmt(b, s, sc) else StmtId.none;
    return b.ast.addStmt(.{ .for_ = .{
        .scope = sc,
        .decls = try b.ast.dupe(ItemId, decls.items),
        .inits = try b.ast.dupe(StmtId, inits.items),
        .cond = cond,
        .steps = try b.ast.dupe(StmtId, steps.items),
        .body = body,
    } });
}

fn lowerForVar(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(ItemId)) !void {
    const ty = if (findTypeChild(b, n)) |t| try lowerType(b, t, scope) else TypeId.none;
    const name = tokenFieldText(b, n, "name") orelse return;
    const init = if (nodeField(b, n, "value")) |v| try lowerExpr(b, v, scope) else ExprId.none;
    const sid = try declare(b, scope, name, .var_, n, ty, init);
    try out.append(b.a, try b.ast.addItem(.{ .var_ = .{ .sym = sid } }));
}

fn lowerForeach(b: *B, n: u32, scope: ScopeId) !StmtId {
    const sc = try openScope(b, scope, .none);
    const array = if (nodeField(b, n, "array")) |a| try lowerLvalue(b, a, scope) else ExprId.none;
    for (b.c.kids(n)) |ch| {
        if (!ch.is_token or !isIdentTok(b, ch.index)) continue;
        if (!eql(fieldOf(b, ch), "loop_vars") and fieldOf(b, ch).len != 0) continue;
        if (eql(fieldOf(b, ch), "loop_vars") or fieldOf(b, ch).len == 0) {
            _ = try declare(b, sc, b.c.tokenText(ch.index), .var_, n, .none, .none);
        }
    }
    const body = if (nodeField(b, n, "body")) |s| try lowerStmt(b, s, sc) else StmtId.none;
    return b.ast.addStmt(.{ .foreach = .{ .scope = sc, .array = array, .body = body } });
}

fn lowerTiming(b: *B, n: u32, scope: ScopeId) !StmtId {
    var exprs: std.ArrayList(ExprId) = .empty;
    defer exprs.deinit(b.a);
    if (childKind(b, n, "EventCtrl")) |e| try harvestExprs(b, e, scope, &exprs);
    const body = if (nodeField(b, n, "body")) |s| try lowerStmt(b, s, scope) else StmtId.none;
    return b.ast.addStmt(.{ .timing = .{ .exprs = try b.ast.dupe(ExprId, exprs.items), .body = body } });
}

fn lowerAssignStmt(b: *B, n: u32, scope: ScopeId) !StmtId {
    const target = if (nodeField(b, n, "target")) |t| try lowerLvalue(b, t, scope) else ExprId.none;
    const op = tokenFieldText(b, n, "op") orelse "=";
    const value = if (nodeField(b, n, "value")) |v| try lowerExpr(b, v, scope) else ExprId.none;
    return b.ast.addStmt(.{ .assign = .{ .op = op, .target = target, .value = value } });
}

fn lowerIncStmt(b: *B, n: u32, scope: ScopeId) !StmtId {
    var op: []const u8 = "++";
    var prefix = false;
    var target: ExprId = .none;
    var seen_lv = false;
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) {
            const t = b.c.tokenText(ch.index);
            if (eql(t, "++") or eql(t, "--")) {
                op = t;
                if (!seen_lv) prefix = true;
            }
        } else if (is(b, ch.index, "LvalueRef") or is(b, ch.index, "LvalueConcat") or eql(fieldOf(b, ch), "target")) {
            seen_lv = true;
            target = try lowerLvalue(b, ch.index, scope);
        }
    }
    return b.ast.addStmt(.{ .inc_dec = .{ .op = op, .target = target, .prefix = prefix } });
}

const Gathered = struct { exprs: []const ExprId, stmts: []const StmtId };

fn gatherAssert(b: *B, n0: u32, scope: ScopeId) !Gathered {
    var n = n0;
    if (is(b, n, "AssertionItem")) {
        if (childKind(b, n, "ConcurrentAssertion")) |c| n = c;
    }
    var exprs: std.ArrayList(ExprId) = .empty;
    defer exprs.deinit(b.a);
    var stmts: std.ArrayList(StmtId) = .empty;
    defer stmts.deinit(b.a);
    if (nodeField(b, n, "cond")) |c| try exprs.append(b.a, try lowerExpr(b, c, scope));
    if (nodeField(b, n, "spec")) |s| try harvestExprs(b, s, scope, &exprs);
    if (nodeField(b, n, "action")) |a| try gatherAction(b, a, scope, &stmts);
    return .{
        .exprs = try b.ast.dupe(ExprId, exprs.items),
        .stmts = try b.ast.dupe(StmtId, stmts.items),
    };
}

fn gatherAction(b: *B, n: u32, scope: ScopeId, out: *std.ArrayList(StmtId)) !void {
    for (b.c.kids(n)) |ch| {
        if (ch.is_token) continue;
        if (is(b, ch.index, "ActionBlock")) {
            try gatherAction(b, ch.index, scope, out);
        } else if (is(b, ch.index, "Statement") or isStmtKind(kind(b, ch.index))) {
            try out.append(b.a, try lowerStmt(b, ch.index, scope));
        }
    }
}

// ───────────────────────── resolution ─────────────────────────

const Hit = struct { host: *Ast, sym: SymId, ns: Namespace };

const PkgLoc = struct { host: *Ast, sym: SymId, scope: ScopeId };

const R = struct {
    a: Allocator,
    ast: *Ast,
    lib: *const Library,

    fn linkImports(r: *R) !void {
        const n = r.ast.imports.items.len;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const pkg_name = r.ast.imports.items[i].pkg_name;
            const node = r.ast.imports.items[i].cst_node;
            if (r.locatePkg(pkg_name)) |pkg| {
                r.ast.imports.items[i].linked = true;
                r.ast.imports.items[i].pkg_sym = pkg.sym;
                r.ast.imports.items[i].pkg_unit = r.unitOf(pkg.host);
            } else {
                try r.diagPkg(pkg_name, node);
            }
        }
        i = 0;
        while (i < n) : (i += 1) {
            const imp = r.ast.imports.items[i];
            const iname = imp.name orelse continue;
            if (!imp.linked or imp.pkg_sym == .none) continue;
            const host = r.hostOf(imp.pkg_unit, r.ast);
            const ps = host.sym(imp.pkg_sym) orelse continue;
            if (r.lookupPkgScope(host, ps.child_scope, iname, .type_ns, 0)) |h| {
                r.ast.imports.items[i].ns = .type_ns;
                r.ast.imports.items[i].imported = h.sym;
            } else if (r.lookupPkgScope(host, ps.child_scope, iname, .value_ns, 0)) |h| {
                r.ast.imports.items[i].ns = .value_ns;
                r.ast.imports.items[i].imported = h.sym;
            } else {
                const msg = try std.fmt.allocPrint(r.a, "unresolved import '{s}::{s}'", .{ imp.pkg_name, iname });
                try r.ast.diags.append(r.a, .{ .kind = .unresolved_import, .cst_node = imp.cst_node, .message = msg });
            }
        }
    }

    fn hostOf(r: *R, unit: u32, owner: *Ast) *Ast {
        if (unit == ast.local_unit) return owner;
        if (unit >= r.lib.units.len) return owner;
        return r.lib.units[unit];
    }

    fn unitOf(r: *R, host: *const Ast) u32 {
        if (host == r.ast) return ast.local_unit;
        for (r.lib.units, 0..) |u, i| if (u == host) return @intCast(i);
        return ast.local_unit;
    }

    fn locatePkg(r: *R, name: []const u8) ?PkgLoc {
        if (r.lib.find(name)) |ref| {
            if (ref.unit >= r.lib.units.len) return null;
            const host = r.lib.units[ref.unit];
            const sy = host.sym(ref.sym) orelse return null;
            return .{ .host = host, .sym = ref.sym, .scope = sy.child_scope };
        }
        if (r.ast.findSymbol(name, .package)) |sid| {
            const sy = r.ast.sym(sid) orelse return null;
            return .{ .host = r.ast, .sym = sid, .scope = sy.child_scope };
        }
        return null;
    }

    fn lookup(r: *R, scope: ScopeId, name: []const u8, ns: Namespace) ?Hit {
        var s = scope;
        while (ast.indexOf(s)) |si| {
            if (si >= r.ast.scopes.items.len) return null;
            if (r.ast.lookupDirect(s, ns, name)) |sid| return .{ .host = r.ast, .sym = sid, .ns = ns };
            if (r.lookupImports(r.ast, s, name, ns, 0)) |h| return h;
            s = r.ast.scopes.items[si].parent;
        }
        return null;
    }

    /// Direct declarations in a package scope, then that package's imports. Does not walk parents.
    fn lookupPkgScope(r: *R, host: *Ast, scope: ScopeId, name: []const u8, ns: Namespace, depth: u8) ?Hit {
        if (depth > 8) return null;
        if (ast.indexOf(scope) == null) return null;
        if (host.lookupDirect(scope, ns, name)) |sid| return .{ .host = host, .sym = sid, .ns = ns };
        return r.lookupImports(host, scope, name, ns, depth);
    }

    fn lookupImports(r: *R, host: *Ast, scope: ScopeId, name: []const u8, ns: Namespace, depth: u8) ?Hit {
        if (depth > 8) return null;
        const si = ast.indexOf(scope) orelse return null;
        if (si >= host.scopes.items.len) return null;
        const ids = host.scopes.items[si].imports.items;
        var found: ?Hit = null;
        for (ids) |iid| {
            const ii = ast.indexOf(iid) orelse continue;
            if (ii >= host.imports.items.len) continue;
            const imp = host.imports.items[ii];
            if (!imp.linked or imp.pkg_sym == .none) continue;
            const ph = r.hostOf(imp.pkg_unit, host);
            const ps = ph.sym(imp.pkg_sym) orelse continue;
            if (imp.name == null) {
                if (r.lookupPkgScope(ph, ps.child_scope, name, ns, depth + 1)) |h| found = h;
            } else if (eql(imp.name.?, name) and imp.ns == ns and imp.imported != .none) {
                found = .{ .host = ph, .sym = imp.imported, .ns = ns };
            }
        }
        return found;
    }

    fn diagName(r: *R, path: ast.Path, node: u32) !void {
        const spelled = try joinPath(r.a, path.segments);
        const msg = try std.fmt.allocPrint(r.a, "unresolved name '{s}'", .{spelled});
        try r.ast.diags.append(r.a, .{ .kind = .unresolved_name, .cst_node = node, .message = msg });
    }
    fn diagPkg(r: *R, name: []const u8, node: u32) !void {
        const msg = try std.fmt.allocPrint(r.a, "unresolved package '{s}'", .{name});
        try r.ast.diags.append(r.a, .{ .kind = .unresolved_package, .cst_node = node, .message = msg });
    }

    fn resolveItems(r: *R, items: []const ItemId, scope: ScopeId) !void {
        for (items) |id| try r.resolveItem(id, scope);
    }

    fn resolveItem(r: *R, id: ItemId, scope: ScopeId) Allocator.Error!void {
        const i = ast.indexOf(id) orelse return;
        if (i >= r.ast.items.items.len) return;
        switch (r.ast.items.items[i]) {
            .package, .module, .interface => |u| {
                try r.resolveItems(u.params, u.scope);
                try r.resolveItems(u.ports, u.scope);
                try r.resolveItems(u.items, u.scope);
            },
            .typedef => |p| try r.resolveSym(p.sym),
            .forward_typedef => |p| try r.resolveSym(p.sym),
            .param => |p| try r.resolveSym(p.sym),
            .port => |p| try r.resolveSym(p.sym),
            .net => |p| try r.resolveSym(p.sym),
            .var_ => |p| try r.resolveSym(p.sym),
            .genvar => |p| try r.resolveSym(p.sym),
            .modport => |p| try r.resolveSym(p.sym),
            .import_, .export_, .null_item => {},
            .assign => |asg| {
                try r.resolveExpr(asg.target, scope);
                try r.resolveExpr(asg.value, scope);
            },
            .always => |al| try r.resolveStmt(al.body, scope),
            .inst => {
                try r.resolveInst(i, scope);
            },
            .function, .task => |s| {
                try r.resolveType(s.ret, scope);
                try r.resolveItems(s.ports, s.scope);
                try r.resolveItems(s.decls, s.scope);
                try r.resolveStmts(s.stmts, s.scope);
            },
            .gen_region => |g| try r.resolveItems(g.items, scope),
            .gen_for => |g| {
                try r.resolveExpr(g.init, g.loop_scope);
                try r.resolveExpr(g.cond, g.loop_scope);
                try r.resolveStmt(g.step, g.loop_scope);
                try r.resolveSym(g.index);
                try r.resolveItems(g.body, g.body_scope);
            },
            .gen_if => |g| {
                try r.resolveExpr(g.cond, scope);
                try r.resolveItems(g.then_items, g.then_scope);
                if (g.else_scope != .none) try r.resolveItems(g.else_items, g.else_scope);
            },
            .gen_case => |g| {
                try r.resolveExpr(g.subject, scope);
                for (g.arms) |arm| {
                    for (arm.labels) |e| try r.resolveExpr(e, scope);
                    try r.resolveItems(arm.items, arm.scope);
                }
            },
            .property => |p| try r.resolveProp(p.sym, p.exprs, scope),
            .sequence => |p| try r.resolveProp(p.sym, p.exprs, scope),
            .assertion => |asg| {
                for (asg.exprs) |e| try r.resolveExpr(e, scope);
                try r.resolveStmts(asg.stmts, scope);
            },
            .elab_task => |t| {
                try r.resolveExpr(t.callee, scope);
                try r.resolveArgs(t.args, scope);
            },
            .clocking => |c| for (c.exprs) |e| try r.resolveExpr(e, scope),
            .unknown => |u| {
                for (u.exprs) |e| try r.resolveExpr(e, scope);
                try r.resolveItems(u.items, scope);
                try r.resolveStmts(u.stmts, scope);
            },
        }
    }

    fn resolveInst(r: *R, idx: usize, scope: ScopeId) !void {
        const inst = r.ast.items.items[idx].inst;
        try r.resolveArgs(inst.params, scope);
        for (inst.hier) |h| {
            try r.resolveSym(h.sym);
            for (h.conns) |c| switch (c) {
                .named => |n| try r.resolveExpr(n.value, scope),
                .positional => |e| try r.resolveExpr(e, scope),
                .wildcard, .empty => {},
            };
        }
        const mod = inst.mod_name;
        if (r.findUnitSym(mod, .module)) |h| {
            r.ast.items.items[idx].inst.mod_sym = h.sym;
            r.ast.items.items[idx].inst.mod_unit = r.unitOf(h.host);
        } else if (r.findUnitSym(mod, .interface)) |h| {
            r.ast.items.items[idx].inst.mod_sym = h.sym;
            r.ast.items.items[idx].inst.mod_unit = r.unitOf(h.host);
        }
    }

    fn findUnitSym(r: *R, name: []const u8, sk: SymKind) ?Hit {
        if (r.ast.findSymbol(name, sk)) |sid| return .{ .host = r.ast, .sym = sid, .ns = .value_ns };
        for (r.lib.units) |u| {
            if (u == r.ast) continue;
            if (u.findSymbol(name, sk)) |sid| return .{ .host = u, .sym = sid, .ns = .value_ns };
        }
        return null;
    }

    fn resolveStmts(r: *R, stmts: []const StmtId, scope: ScopeId) !void {
        for (stmts) |s| try r.resolveStmt(s, scope);
    }

    fn resolveStmt(r: *R, id: StmtId, scope: ScopeId) Allocator.Error!void {
        const i = ast.indexOf(id) orelse return;
        if (i >= r.ast.stmts.items.len) return;
        switch (r.ast.stmts.items[i]) {
            .block => |s| try r.resolveStmts(s.stmts, s.scope),
            .if_ => |s| {
                try r.resolveExpr(s.cond, scope);
                try r.resolveStmt(s.then_s, scope);
                try r.resolveStmt(s.else_s, scope);
            },
            .case_ => |s| {
                try r.resolveExpr(s.subject, scope);
                for (s.items) |arm| {
                    for (arm.labels) |e| try r.resolveExpr(e, scope);
                    try r.resolveStmt(arm.body, scope);
                }
            },
            .for_ => |s| {
                try r.resolveItems(s.decls, s.scope);
                try r.resolveStmts(s.inits, s.scope);
                try r.resolveExpr(s.cond, s.scope);
                try r.resolveStmts(s.steps, s.scope);
                try r.resolveStmt(s.body, s.scope);
            },
            .foreach => |s| {
                try r.resolveExpr(s.array, scope);
                try r.resolveStmt(s.body, s.scope);
            },
            .repeat => |s| {
                try r.resolveExpr(s.count, scope);
                try r.resolveStmt(s.body, scope);
            },
            .while_ => |s| {
                try r.resolveExpr(s.cond, scope);
                try r.resolveStmt(s.body, scope);
            },
            .do_while => |s| {
                try r.resolveStmt(s.body, scope);
                try r.resolveExpr(s.cond, scope);
            },
            .timing => |s| {
                for (s.exprs) |e| try r.resolveExpr(e, scope);
                try r.resolveStmt(s.body, scope);
            },
            .assign => |s| {
                try r.resolveExpr(s.target, scope);
                try r.resolveExpr(s.value, scope);
            },
            .inc_dec => |s| try r.resolveExpr(s.target, scope),
            .call => |s| {
                try r.resolveExpr(s.callee, scope);
                try r.resolveArgs(s.args, scope);
            },
            .void_call => |e| try r.resolveExpr(e, scope),
            .return_ => |e| try r.resolveExpr(e, scope),
            .assertion => |s| {
                for (s.exprs) |e| try r.resolveExpr(e, scope);
                try r.resolveStmts(s.stmts, scope);
            },
            .break_, .continue_, .null_, .unknown => {},
        }
    }

    fn resolveAllSyms(r: *R) !void {
        const n = r.ast.syms.items.len;
        var i: usize = 0;
        while (i < n) : (i += 1) try r.resolveSym(ast.idOf(SymId, i));
    }

    fn resolveSym(r: *R, sid: SymId) !void {
        const s = r.ast.sym(sid) orelse return;
        const scope = s.scope;
        const ty = s.ty;
        const init = s.init;
        const dims = s.unpacked;
        try r.resolveType(ty, scope);
        try r.resolveExpr(init, scope);
        try r.resolveDims(dims, scope);
    }

    fn resolveDims(r: *R, dims: []const Dim, scope: ScopeId) !void {
        for (dims) |d| {
            try r.resolveExpr(d.hi, scope);
            try r.resolveExpr(d.lo, scope);
        }
    }

    fn resolveType(r: *R, id: TypeId, scope: ScopeId) Allocator.Error!void {
        const i = ast.indexOf(id) orelse return;
        if (i >= r.ast.types.items.len) return;
        switch (r.ast.types.items[i]) {
            .named => try r.resolveNamed(i, scope),
            .integer_vector => |v| try r.resolveDims(v.packed_dims, scope),
            .implicit => |v| try r.resolveDims(v.packed_dims, scope),
            .struct_union => |s| {
                try r.resolveDims(s.packed_dims, scope);
                for (s.members) |m| {
                    try r.resolveType(m.ty, scope);
                    try r.resolveDims(m.unpacked, scope);
                }
            },
            .enum_ => |e| {
                try r.resolveType(e.base, scope);
                try r.resolveDims(e.packed_dims, scope);
                for (e.members) |m| {
                    try r.resolveExpr(m.value, scope);
                    try r.resolveExpr(m.width, scope);
                }
            },
            .void, .integer_atom, .unresolved, .error_ => {},
        }
    }

    fn resolveProp(r: *R, sid: SymId, exprs: []const ExprId, scope: ScopeId) !void {
        const sc = if (r.ast.sym(sid)) |s| (if (s.child_scope != .none) s.child_scope else s.scope) else scope;
        try r.resolveSym(sid);
        for (exprs) |e| try r.resolveExpr(e, sc);
    }

    fn resolveNamed(r: *R, idx: usize, scope: ScopeId) !void {
        var nm = r.ast.types.items[idx].named;
        if (nm.done) return;
        var ns: Namespace = .type_ns;
        try r.bindPath(&nm.path, &nm.resolved, &nm.unit, &ns, scope, false, nm.bind);
        r.ast.types.items[idx].named.resolved = nm.resolved;
        r.ast.types.items[idx].named.unit = nm.unit;
        r.ast.types.items[idx].named.done = true;
        try r.resolveDims(r.ast.types.items[idx].named.packed_dims, scope);
    }

    fn resolveExpr(r: *R, id: ExprId, scope: ScopeId) Allocator.Error!void {
        const i = ast.indexOf(id) orelse return;
        if (i >= r.ast.exprs.items.len) return;
        switch (r.ast.exprs.items[i]) {
            .name => try r.resolveName(i, scope),
            .unary => |u| try r.resolveExpr(u.operand, scope),
            .binary => |bn| {
                try r.resolveExpr(bn.lhs, scope);
                try r.resolveExpr(bn.rhs, scope);
            },
            .cond => |c| {
                try r.resolveExpr(c.cond, scope);
                try r.resolveExpr(c.then_e, scope);
                try r.resolveExpr(c.else_e, scope);
            },
            .select => |s| {
                try r.resolveExpr(s.base, scope);
                try r.resolveExpr(s.index, scope);
                try r.resolveExpr(s.lo, scope);
            },
            .member => |m| try r.resolveExpr(m.base, scope),
            .call => |c| {
                try r.resolveExpr(c.callee, scope);
                try r.resolveArgs(c.args, scope);
            },
            .cast => try r.resolveCast(i, scope),
            .concat => |xs| for (xs) |e| try r.resolveExpr(e, scope),
            .repl => |p| {
                try r.resolveExpr(p.count, scope);
                for (p.elems) |e| try r.resolveExpr(e, scope);
            },
            .stream => |s| {
                try r.resolveExpr(s.slice, scope);
                for (s.elems) |e| try r.resolveExpr(e, scope);
            },
            .pattern => |ps| for (ps) |p| {
                try r.resolveExpr(p.key_expr, scope);
                try r.resolveExpr(p.value, scope);
            },
            .typed_pattern => |p| {
                try r.resolveExpr(p.base, scope);
                for (p.items) |it| {
                    try r.resolveExpr(it.key_expr, scope);
                    try r.resolveExpr(it.value, scope);
                }
            },
            .paren => |e| try r.resolveExpr(e, scope),
            .inside => |ins| {
                try r.resolveExpr(ins.lhs, scope);
                for (ins.items) |e| try r.resolveExpr(e, scope);
            },
            .sys_name, .number, .string, .unresolved => {},
        }
    }

    fn resolveName(r: *R, idx: usize, scope: ScopeId) !void {
        var nm = r.ast.exprs.items[idx].name;
        if (nm.done) return;
        nm.done = true;
        var as_ns: Namespace = .value_ns;
        try r.bindPath(&nm.path, &nm.resolved, &nm.unit, &as_ns, scope, true, nm.bind);
        nm.as = as_ns;
        r.ast.exprs.items[idx].name = nm;
    }

    /// `want_value` tries the value namespace first, then the type namespace (expression context).
    /// Otherwise only the type namespace is searched.
    fn bindPath(
        r: *R,
        path: *const ast.Path,
        resolved: *SymId,
        unit: *u32,
        as_ns: *Namespace,
        scope: ScopeId,
        want_value: bool,
        bind_name: bool,
    ) !void {
        const segs = path.segments;
        if (segs.len == 0) return;
        if (segs.len == 1) {
            const seg = segs[0];
            if (want_value) {
                if (r.lookup(scope, seg, .value_ns)) |h| {
                    resolved.* = h.sym;
                    unit.* = r.unitOf(h.host);
                    as_ns.* = .value_ns;
                    return;
                }
            }
            if (r.lookup(scope, seg, .type_ns)) |h| {
                resolved.* = h.sym;
                unit.* = r.unitOf(h.host);
                as_ns.* = .type_ns;
                return;
            }
            if (bind_name) try r.diagName(path.*, 0);
            return;
        }
        const pkg = r.locatePkg(segs[0]) orelse {
            if (bind_name) try r.diagName(path.*, 0);
            return;
        };
        if (segs.len != 2) {
            if (bind_name) try r.diagName(path.*, 0);
            return;
        }
        const hit = if (want_value)
            r.lookupPkgScope(pkg.host, pkg.scope, segs[1], .value_ns, 0) orelse
                r.lookupPkgScope(pkg.host, pkg.scope, segs[1], .type_ns, 0)
        else
            r.lookupPkgScope(pkg.host, pkg.scope, segs[1], .type_ns, 0);
        if (hit) |h| {
            resolved.* = h.sym;
            unit.* = r.unitOf(h.host);
            as_ns.* = h.ns;
        } else if (bind_name) try r.diagName(path.*, 0);
    }

    fn resolveCast(r: *R, idx: usize, scope: ScopeId) !void {
        const c = r.ast.exprs.items[idx].cast;
        try r.resolveType(c.type_part, scope);
        try r.resolveExpr(c.width, scope);
        try r.resolveExpr(c.value, scope);
        if (c.style != .unknown) return;
        var style = c.style;
        var ty = c.type_part;
        if (ast.indexOf(c.width)) |wi| {
            if (wi < r.ast.exprs.items.len and r.ast.exprs.items[wi] == .name) {
                const nm = r.ast.exprs.items[wi].name;
                if (nm.as == .type_ns and nm.resolved != .none) {
                    style = .type_cast;
                    ty = try r.ast.addType(.{ .named = .{
                        .path = nm.path,
                        .resolved = nm.resolved,
                        .unit = nm.unit,
                        .done = true,
                    } });
                } else if (nm.resolved != .none) style = .width_cast;
            } else style = .width_cast;
        }
        r.ast.exprs.items[idx].cast.style = style;
        r.ast.exprs.items[idx].cast.type_part = ty;
    }

    fn resolveArgs(r: *R, args: []CallArg, scope: ScopeId) !void {
        for (args) |*arg| switch (arg.*) {
            .expr => |e| {
                try r.resolveExpr(e, scope);
                if (ast.indexOf(e)) |ei| {
                    if (ei < r.ast.exprs.items.len and r.ast.exprs.items[ei] == .name) {
                        const nm = r.ast.exprs.items[ei].name;
                        if (nm.as == .type_ns and nm.resolved != .none) {
                            const tid = try r.ast.addType(.{ .named = .{
                                .path = nm.path,
                                .resolved = nm.resolved,
                                .unit = nm.unit,
                                .done = true,
                            } });
                            arg.* = .{ .type_arg = tid };
                        }
                    }
                }
            },
            .type_arg => |t| try r.resolveType(t, scope),
            .named => {
                var n = arg.named;
                if (n.ty != .none) try r.resolveType(n.ty, scope);
                if (n.value != .none) {
                    try r.resolveExpr(n.value, scope);
                    if (ast.indexOf(n.value)) |ei| {
                        if (ei < r.ast.exprs.items.len and r.ast.exprs.items[ei] == .name) {
                            const nm = r.ast.exprs.items[ei].name;
                            if (nm.as == .type_ns and nm.resolved != .none) {
                                n.ty = try r.ast.addType(.{ .named = .{
                                    .path = nm.path,
                                    .resolved = nm.resolved,
                                    .unit = nm.unit,
                                    .done = true,
                                } });
                                n.value = .none;
                            }
                        }
                    }
                }
                arg.* = .{ .named = n };
            },
            .empty => {},
        };
    }
};

fn joinPath(a: Allocator, segs: []const []const u8) ![]u8 {
    var n: usize = 0;
    for (segs, 0..) |s, i| {
        if (i != 0) n += 2;
        n += s.len;
    }
    const buf = try a.alloc(u8, n);
    var w: usize = 0;
    for (segs, 0..) |s, i| {
        if (i != 0) {
            buf[w] = ':';
            buf[w + 1] = ':';
            w += 2;
        }
        @memcpy(buf[w..][0..s.len], s);
        w += s.len;
    }
    return buf;
}
