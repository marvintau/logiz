//! ast.zig — Typed AST for the synthesizable SystemVerilog subset.
//!
//! Flat arrays and typed indices, same idea as ir.zig / cst.zig. Strings are slices of the
//! CST source (the Ast does not own that text). Allocate `Ast` from an arena; `deinit` of the
//! arena frees every array, scope map, and diagnostic.
//!
//! `SymId` / `ExprId` / … value `none` is "absent". A resolved name that lives in this Ast uses
//! `local_unit`; a name resolved into another unit of a `Library` stores that unit's index.

const std = @import("std");

pub const local_unit: u32 = std.math.maxInt(u32);

pub const SymId = enum(u32) { none = std.math.maxInt(u32), _ };
pub const ExprId = enum(u32) { none = std.math.maxInt(u32), _ };
pub const TypeId = enum(u32) { none = std.math.maxInt(u32), _ };
pub const StmtId = enum(u32) { none = std.math.maxInt(u32), _ };
pub const ItemId = enum(u32) { none = std.math.maxInt(u32), _ };
pub const ScopeId = enum(u32) { none = std.math.maxInt(u32), _ };
pub const ImportId = enum(u32) { none = std.math.maxInt(u32), _ };

pub fn indexOf(id: anytype) ?usize {
    const i: u32 = @backingInt(id);
    if (i == std.math.maxInt(u32)) return null;
    return i;
}

pub fn idOf(comptime T: type, i: usize) T {
    return @fromBackingInt(@intCast(@as(u32, @intCast(i))));
}

pub const Namespace = enum { type_ns, value_ns };

pub const SymKind = enum {
    package,
    module,
    interface,
    typedef,
    type_param,
    enum_member,
    value_param,
    port,
    net,
    var_,
    genvar,
    function,
    task,
    instance,
    modport,
    property,
    sequence,
};

pub const Symbol = struct {
    name: []const u8,
    kind: SymKind,
    /// Scope whose map holds this name.
    scope: ScopeId,
    /// Scope owned by a package, module, interface, function, task, or sequence. Otherwise `none`.
    child_scope: ScopeId = .none,
    cst_node: u32 = 0,
    ty: TypeId = .none,
    init: ExprId = .none,
    unpacked: []const Dim = &.{},
    /// "input" / "output" / "inout" for ports; net type keyword for nets. Null otherwise.
    dir: ?[]const u8 = null,
};

pub const Scope = struct {
    parent: ScopeId,
    owner: SymId,
    types: std.StringHashMapUnmanaged(SymId) = .empty,
    values: std.StringHashMapUnmanaged(SymId) = .empty,
    imports: std.ArrayList(ImportId) = .empty,
};

/// One import clause. `name == null` is `import pkg::*`.
pub const Import = struct {
    pkg_name: []const u8,
    name: ?[]const u8,
    cst_node: u32,
    scope: ScopeId,
    /// Filled by resolve. `linked` means the package itself was found.
    pkg_unit: u32 = local_unit,
    pkg_sym: SymId = .none,
    linked: bool = false,
    /// Namespace of a specific (`pkg::foo`) import. Wildcard imports both.
    ns: Namespace = .value_ns,
    /// Symbol inside the package Ast for a specific import.
    imported: SymId = .none,
};

pub const Path = struct {
    segments: []const []const u8,
};

pub const Dim = struct {
    hi: ExprId,
    /// `none` when an unpacked dimension is a size (`[N]`) rather than a range (`[hi:lo]`).
    lo: ExprId = .none,
};

pub const StructMember = struct {
    name: []const u8,
    ty: TypeId,
    unpacked: []const Dim = &.{},
};

pub const EnumMember = struct {
    name: []const u8,
    sym: SymId,
    value: ExprId = .none,
    /// The expression inside `NAME[expr]` (enum member range), if any.
    width: ExprId = .none,
};

pub const Type = union(enum) {
    void,
    integer_vector: struct {
        kw: []const u8,
        signedness: ?[]const u8 = null,
        packed_dims: []const Dim = &.{},
    },
    integer_atom: struct {
        kw: []const u8,
        signedness: ?[]const u8 = null,
    },
    named: struct {
        path: Path,
        packed_dims: []const Dim = &.{},
        resolved: SymId = .none,
        unit: u32 = local_unit,
        /// When false, a failure to resolve is not a diagnostic (not used for types today).
        bind: bool = true,
        done: bool = false,
    },
    struct_union: struct {
        kw: []const u8,
        is_packed: bool,
        signedness: ?[]const u8 = null,
        members: []const StructMember,
        packed_dims: []const Dim = &.{},
    },
    enum_: struct {
        base: TypeId = .none,
        members: []const EnumMember,
        packed_dims: []const Dim = &.{},
    },
    implicit: struct {
        signedness: ?[]const u8 = null,
        packed_dims: []const Dim = &.{},
    },
    unresolved: Path,
    /// Hole left where the CST had an Error node.
    error_,
};

pub const CastStyle = enum { type_cast, width_cast, unknown };
pub const SelectKind = enum { index, range, plus, minus };

pub const CallArg = union(enum) {
    expr: ExprId,
    type_arg: TypeId,
    empty,
    /// `.name(value)`. A type argument sets `ty` and leaves `value` as `none`
    /// (for example `.T(logic [3:0])`). Resolve may move a type-name `value` into `ty`.
    named: struct { name: []const u8, value: ExprId = .none, ty: TypeId = .none },
};

pub const PatternItem = struct {
    key_expr: ExprId = .none,
    key_name: ?[]const u8 = null,
    is_default: bool = false,
    value: ExprId = .none,
};

pub const Expr = union(enum) {
    name: struct {
        path: Path,
        resolved: SymId = .none,
        unit: u32 = local_unit,
        /// Filled by resolve: which namespace the hit came from.
        as: Namespace = .value_ns,
        /// False for assignment-pattern member keys (identifiers that are not bindings).
        bind: bool = true,
        /// Set once resolve has considered this name (success or failure).
        done: bool = false,
    },
    sys_name: []const u8,
    number: []const u8,
    string: []const u8,
    unary: struct { op: []const u8, operand: ExprId },
    binary: struct { op: []const u8, lhs: ExprId, rhs: ExprId },
    cond: struct { cond: ExprId, then_e: ExprId, else_e: ExprId },
    select: struct { base: ExprId, index: ExprId, lo: ExprId = .none, kind: SelectKind },
    member: struct { base: ExprId, name: []const u8 },
    call: struct { callee: ExprId, args: []CallArg },
    cast: struct {
        style: CastStyle,
        type_part: TypeId = .none,
        width: ExprId = .none,
        value: ExprId,
    },
    concat: []const ExprId,
    repl: struct { count: ExprId, elems: []const ExprId },
    stream: struct { dir: []const u8, slice: ExprId = .none, elems: []const ExprId },
    pattern: []const PatternItem,
    typed_pattern: struct { base: ExprId, items: []const PatternItem },
    paren: ExprId,
    inside: struct { lhs: ExprId, items: []const ExprId },
    /// Hole left where the CST had an Error node.
    unresolved,
};

pub const CaseArm = struct {
    labels: []const ExprId = &.{},
    is_default: bool = false,
    body: StmtId = .none,
};

pub const Stmt = union(enum) {
    block: struct { scope: ScopeId, stmts: []const StmtId },
    if_: struct { qual: ?[]const u8 = null, cond: ExprId, then_s: StmtId, else_s: StmtId = .none },
    case_: struct {
        qual: ?[]const u8 = null,
        kw: []const u8,
        subject: ExprId,
        inside: bool = false,
        items: []const CaseArm,
    },
    for_: struct {
        scope: ScopeId,
        decls: []const ItemId = &.{},
        inits: []const StmtId = &.{},
        cond: ExprId = .none,
        steps: []const StmtId = &.{},
        body: StmtId = .none,
    },
    foreach: struct { scope: ScopeId, array: ExprId, body: StmtId = .none },
    repeat: struct { count: ExprId, body: StmtId = .none },
    while_: struct { cond: ExprId, body: StmtId = .none },
    do_while: struct { body: StmtId = .none, cond: ExprId },
    timing: struct { exprs: []const ExprId = &.{}, body: StmtId = .none },
    assign: struct { op: []const u8, target: ExprId, value: ExprId },
    inc_dec: struct { op: []const u8, target: ExprId, prefix: bool },
    call: struct { callee: ExprId, args: []CallArg = &.{} },
    void_call: ExprId,
    return_: ExprId,
    break_,
    continue_,
    null_,
    /// Immediate or concurrent assertion. Expressions (including property names) and action statements.
    assertion: struct { exprs: []const ExprId = &.{}, stmts: []const StmtId = &.{} },
    unknown,
};

pub const PortConn = union(enum) {
    wildcard,
    named: struct { name: []const u8, value: ExprId = .none },
    positional: ExprId,
    empty,
};

pub const HierInst = struct {
    name: []const u8,
    sym: SymId,
    unpacked: []const Dim = &.{},
    conns: []const PortConn = &.{},
};

pub const GenArm = struct {
    labels: []const ExprId = &.{},
    is_default: bool = false,
    scope: ScopeId,
    items: []const ItemId = &.{},
};

pub const UnitBody = struct {
    sym: SymId,
    scope: ScopeId,
    params: []const ItemId = &.{},
    ports: []const ItemId = &.{},
    items: []const ItemId = &.{},
};

pub const Subr = struct {
    sym: SymId,
    scope: ScopeId,
    ret: TypeId = .none,
    ports: []const ItemId = &.{},
    decls: []const ItemId = &.{},
    stmts: []const StmtId = &.{},
};

pub const Item = union(enum) {
    package: UnitBody,
    module: UnitBody,
    interface: UnitBody,
    typedef: struct { sym: SymId },
    forward_typedef: struct { sym: SymId },
    param: struct { sym: SymId, is_local: bool, is_type: bool },
    port: struct { sym: SymId },
    net: struct { sym: SymId },
    var_: struct { sym: SymId },
    genvar: struct { sym: SymId },
    import_: ImportId,
    export_: struct { pkg_name: []const u8, name: ?[]const u8 = null, wildcard_all: bool = false },
    assign: struct { target: ExprId, value: ExprId },
    always: struct { kw: []const u8, body: StmtId },
    inst: struct {
        mod_name: []const u8,
        mod_sym: SymId = .none,
        mod_unit: u32 = local_unit,
        params: []CallArg = &.{},
        hier: []const HierInst,
    },
    function: Subr,
    task: Subr,
    gen_region: struct { items: []const ItemId },
    gen_for: struct {
        loop_scope: ScopeId,
        index: SymId = .none,
        init: ExprId = .none,
        cond: ExprId = .none,
        step: StmtId = .none,
        body_scope: ScopeId,
        body: []const ItemId = &.{},
    },
    gen_if: struct {
        cond: ExprId,
        then_scope: ScopeId,
        then_items: []const ItemId = &.{},
        else_scope: ScopeId = .none,
        else_items: []const ItemId = &.{},
    },
    gen_case: struct { subject: ExprId, arms: []const GenArm },
    modport: struct { sym: SymId },
    property: struct { sym: SymId, exprs: []const ExprId = &.{} },
    sequence: struct { sym: SymId, exprs: []const ExprId = &.{} },
    assertion: struct { exprs: []const ExprId = &.{}, stmts: []const StmtId = &.{} },
    elab_task: struct { callee: ExprId, args: []CallArg = &.{} },
    clocking: struct { exprs: []const ExprId = &.{} },
    null_item,
    /// Unrecognized CST node. Children that are declarations, statements, or expressions are still recorded.
    unknown: struct {
        kind: []const u8,
        exprs: []const ExprId = &.{},
        items: []const ItemId = &.{},
        stmts: []const StmtId = &.{},
    },
};

pub const DiagKind = enum { unresolved_name, unresolved_package, unresolved_import };

pub const Diag = struct {
    kind: DiagKind,
    cst_node: u32,
    message: []const u8,
};

pub const Ast = struct {
    a: std.mem.Allocator,
    exprs: std.ArrayList(Expr) = .empty,
    types: std.ArrayList(Type) = .empty,
    stmts: std.ArrayList(Stmt) = .empty,
    items: std.ArrayList(Item) = .empty,
    syms: std.ArrayList(Symbol) = .empty,
    scopes: std.ArrayList(Scope) = .empty,
    imports: std.ArrayList(Import) = .empty,
    diags: std.ArrayList(Diag) = .empty,
    /// Compilation-unit scope ($unit).
    root: ScopeId = .none,
    top: []const ItemId = &.{},

    pub fn init(a: std.mem.Allocator) !Ast {
        var self: Ast = .{ .a = a };
        try self.scopes.append(a, .{ .parent = .none, .owner = .none });
        self.root = idOf(ScopeId, 0);
        return self;
    }

    pub fn addExpr(self: *Ast, e: Expr) !ExprId {
        try self.exprs.append(self.a, e);
        return idOf(ExprId, self.exprs.items.len - 1);
    }
    pub fn addType(self: *Ast, t: Type) !TypeId {
        try self.types.append(self.a, t);
        return idOf(TypeId, self.types.items.len - 1);
    }
    pub fn addStmt(self: *Ast, s: Stmt) !StmtId {
        try self.stmts.append(self.a, s);
        return idOf(StmtId, self.stmts.items.len - 1);
    }
    pub fn addItem(self: *Ast, it: Item) !ItemId {
        try self.items.append(self.a, it);
        return idOf(ItemId, self.items.items.len - 1);
    }
    pub fn addSym(self: *Ast, s: Symbol) !SymId {
        try self.syms.append(self.a, s);
        return idOf(SymId, self.syms.items.len - 1);
    }
    pub fn addScope(self: *Ast, parent: ScopeId, owner: SymId) !ScopeId {
        try self.scopes.append(self.a, .{ .parent = parent, .owner = owner });
        return idOf(ScopeId, self.scopes.items.len - 1);
    }

    pub fn sym(self: *const Ast, id: SymId) ?*const Symbol {
        const i = indexOf(id) orelse return null;
        if (i >= self.syms.items.len) return null;
        return &self.syms.items[i];
    }
    pub fn symMut(self: *Ast, id: SymId) ?*Symbol {
        const i = indexOf(id) orelse return null;
        if (i >= self.syms.items.len) return null;
        return &self.syms.items[i];
    }

    /// Insert `name` → `sid` into one namespace of `scope`. A later declaration of the same name shadows.
    pub fn bind(self: *Ast, scope: ScopeId, ns: Namespace, name: []const u8, sid: SymId) !void {
        const sc = &self.scopes.items[indexOf(scope).?];
        const map = if (ns == .type_ns) &sc.types else &sc.values;
        try map.put(self.a, name, sid);
    }

    pub fn lookupDirect(self: *const Ast, scope: ScopeId, ns: Namespace, name: []const u8) ?SymId {
        const i = indexOf(scope) orelse return null;
        if (i >= self.scopes.items.len) return null;
        const sc = &self.scopes.items[i];
        const map = if (ns == .type_ns) &sc.types else &sc.values;
        return map.get(name);
    }

    pub fn addImport(self: *Ast, scope: ScopeId, imp: Import) !ImportId {
        try self.imports.append(self.a, imp);
        const id = idOf(ImportId, self.imports.items.len - 1);
        try self.scopes.items[indexOf(scope).?].imports.append(self.a, id);
        return id;
    }

    pub fn dupe(self: *Ast, comptime T: type, s: []const T) ![]T {
        if (s.len == 0) return &.{};
        return self.a.dupe(T, s);
    }

    /// First symbol with this name, optionally restricted to `kind`.
    pub fn findSymbol(self: *const Ast, name: []const u8, kind: ?SymKind) ?SymId {
        for (self.syms.items, 0..) |s, i| {
            if (kind) |k| if (s.kind != k) continue;
            if (std.mem.eql(u8, s.name, name)) return idOf(SymId, i);
        }
        return null;
    }
};
