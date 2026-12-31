// Copyright (C) 2026 Xyragen
// Proprietary Software
// All Rights Reserved.
//
// Use of this software is permitted only as authorized
// under an applicable license agreement.
//
// Unauthorized copying, modification, or redistribution
// of the source code is prohibited.

const diag = @import("diag.zig");
const types = @import("types.zig");

pub const Loc = diag.Loc;

pub const Qualifiers = struct {
    isConst: bool = false,
    isConstexpr: bool = false,
    isStatic: bool = false,
    isInline: bool = false,
    isVolatile: bool = false,
    space: ?types.AddrSpace = null,
};

// A type as written in source. Builtin template names keep their arguments
// so code generation can print the original spelling.
pub const TemplateArg = union(enum) {
    ty: TypeRef,
    expr: *Expr,
    name: []const u8,
};

pub const TypeRef = struct {
    loc: Loc,
    quals: Qualifiers = .{},
    base: []const u8 = "",
    templateArgs: []TemplateArg = &.{},
    ptrDepth: u32 = 0,
    isRef: bool = false,
};

pub const UnaryOp = enum {
    neg,
    plus,
    logicalNot,
    bitNot,
    preInc,
    preDec,
    postInc,
    postDec,
    deref,
    addrOf,

    pub fn text(self: UnaryOp) []const u8 {
        return switch (self) {
            .neg => "-",
            .plus => "+",
            .logicalNot => "!",
            .bitNot => "~",
            .preInc, .postInc => "++",
            .preDec, .postDec => "--",
            .deref => "*",
            .addrOf => "&",
        };
    }
};

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    shl,
    shr,
    bitAnd,
    bitOr,
    bitXor,
    eq,
    ne,
    lt,
    gt,
    le,
    ge,
    logicalAnd,
    logicalOr,

    pub fn text(self: BinaryOp) []const u8 {
        return switch (self) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .mod => "%",
            .shl => "<<",
            .shr => ">>",
            .bitAnd => "&",
            .bitOr => "|",
            .bitXor => "^",
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .gt => ">",
            .le => "<=",
            .ge => ">=",
            .logicalAnd => "&&",
            .logicalOr => "||",
        };
    }
};

pub const AssignOp = enum {
    assign,
    add,
    sub,
    mul,
    div,
    mod,
    shl,
    shr,
    bitAnd,
    bitOr,
    bitXor,

    pub fn text(self: AssignOp) []const u8 {
        return switch (self) {
            .assign => "=",
            .add => "+=",
            .sub => "-=",
            .mul => "*=",
            .div => "/=",
            .mod => "%=",
            .shl => "<<=",
            .shr => ">>=",
            .bitAnd => "&=",
            .bitOr => "|=",
            .bitXor => "^=",
        };
    }
};

pub const Expr = union(enum) {
    intLit: struct { loc: Loc, text: []const u8 },
    floatLit: struct { loc: Loc, text: []const u8 },
    boolLit: struct { loc: Loc, value: bool },
    stringLit: struct { loc: Loc, text: []const u8 },
    charLit: struct { loc: Loc, text: []const u8 },
    ident: struct { loc: Loc, name: []const u8 },
    unary: struct { loc: Loc, op: UnaryOp, operand: *Expr },
    binary: struct { loc: Loc, op: BinaryOp, lhs: *Expr, rhs: *Expr },
    assign: struct { loc: Loc, op: AssignOp, lhs: *Expr, rhs: *Expr },
    ternary: struct { loc: Loc, cond: *Expr, then: *Expr, else_: *Expr },
    call: struct { loc: Loc, callee: *Expr, args: []*Expr },
    index: struct { loc: Loc, base: *Expr, idx: *Expr },
    member: struct { loc: Loc, base: *Expr, name: []const u8, is_arrow: bool = false },
    cast: struct { loc: Loc, ty: TypeRef, operand: *Expr, is_bitcast: bool = false },
    sizeofType: struct { loc: Loc, ty: TypeRef },
    initList: struct { loc: Loc, elems: []*Expr },

    pub fn getLoc(self: *const Expr) Loc {
        return switch (self.*) {
            inline else => |v| v.loc,
        };
    }
};

pub const VarDecl = struct {
    loc: Loc,
    attrs: []types.AttrVal = &.{},
    quals: Qualifiers = .{},
    ty: TypeRef,
    name: []const u8,
    nameLoc: Loc,
    arrayDims: []*Expr = &.{},
    init: ?*Expr = null,
};

pub const FieldDecl = struct {
    loc: Loc,
    attrs: []types.AttrVal = &.{},
    ty: TypeRef,
    name: []const u8,
    nameLoc: Loc,
    arrayDims: []*Expr = &.{},
};

pub const Param = struct {
    loc: Loc,
    attrs: []types.AttrVal = &.{},
    quals: Qualifiers = .{},
    ty: TypeRef,
    name: ?[]const u8 = null,
    nameLoc: Loc,
    arrayDims: []*Expr = &.{},
};

pub const StructDecl = struct {
    loc: Loc,
    attrs: []types.AttrVal = &.{},
    name: []const u8,
    nameLoc: Loc,
    fields: []FieldDecl,
};

pub const FunctionDecl = struct {
    loc: Loc,
    attrs: []types.AttrVal = &.{},
    stage: types.Stage = .none,
    quals: Qualifiers = .{},
    retTy: TypeRef,
    name: []const u8,
    nameLoc: Loc,
    params: []Param,
    body: ?*Stmt = null,
};

pub const EnumMember = struct {
    loc: Loc,
    name: []const u8,
    value: ?*Expr = null,
};

pub const EnumDecl = struct {
    loc: Loc,
    name: []const u8,
    nameLoc: Loc,
    underlying: ?TypeRef = null,
    members: []EnumMember,
};

pub const AliasDecl = struct {
    loc: Loc,
    name: []const u8,
    nameLoc: Loc,
    ty: TypeRef,
};

pub const StaticAssert = struct {
    loc: Loc,
    cond: *Expr,
    msg: []const u8,
};

pub const TopDecl = union(enum) {
    struct_: StructDecl,
    func: FunctionDecl,
    global: VarDecl,
    alias: AliasDecl,
    enum_: EnumDecl,
    static_assert: StaticAssert,
    raw: struct { loc: Loc, text: []const u8 },

    pub fn getLoc(self: *const TopDecl) Loc {
        return switch (self.*) {
            .struct_ => |d| d.loc,
            .func => |d| d.loc,
            .global => |d| d.loc,
            .alias => |d| d.loc,
            .enum_ => |d| d.loc,
            .static_assert => |d| d.loc,
            .raw => |d| d.loc,
        };
    }
};

pub const Stmt = union(enum) {
    block: struct { loc: Loc, stmts: []*Stmt },
    varDecl: []*VarDecl,
    expr: struct { loc: Loc, e: *Expr },
    ifStmt: struct { loc: Loc, cond: *Expr, then: *Stmt, else_: ?*Stmt },
    forStmt: struct { loc: Loc, init: ?*Stmt, cond: ?*Expr, step: ?*Expr, body: *Stmt },
    whileStmt: struct { loc: Loc, cond: *Expr, body: *Stmt },
    doWhileStmt: struct { loc: Loc, body: *Stmt, cond: *Expr },
    switchStmt: struct { loc: Loc, cond: *Expr, body: *Stmt },
    caseStmt: struct { loc: Loc, value: ?*Expr },
    returnStmt: struct { loc: Loc, value: ?*Expr },
    breakStmt: struct { loc: Loc },
    continueStmt: struct { loc: Loc },
    staticAssert: StaticAssert,
    empty: struct { loc: Loc },

    pub fn getLoc(self: *const Stmt) Loc {
        return switch (self.*) {
            inline else => |v| v.loc,
        };
    }
};

pub const Unit = struct {
    decls: []TopDecl,
};
