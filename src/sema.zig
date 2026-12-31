// Copyright (C) 2026 Xyragen
// Proprietary Software
// All Rights Reserved.
//
// Use of this software is permitted only as authorized
// under an applicable license agreement.
//
// Unauthorized copying, modification, or redistribution
// of the source code is prohibited.

const std = @import("std");
const diag = @import("diag.zig");
const ast = @import("ast.zig");
const types = @import("types.zig");

const TypeId = types.TypeId;
const Scalar = types.Scalar;

const VarInfo = struct {
    ty: TypeId,
    isConst: bool = false,
    loc: diag.Loc,
};

const ParamInfo = struct {
    ty: TypeId,
    callTy: TypeId,
    isRef: bool = false,
    refConst: bool = false,
    name: ?[]const u8,
};

const FuncInfo = struct {
    decl: *const ast.FunctionDecl,
    ret: TypeId,
    params: []ParamInfo,
    stage: types.Stage,
};

const Scope = std.StringHashMap(VarInfo);

const Sema = struct {
    alloc: std.mem.Allocator,
    rep: *diag.Reporter,
    unit: *const ast.Unit,
    arena: types.TypeArena,
    structDecls: std.StringHashMap(*const ast.StructDecl),
    structIds: std.StringHashMap(TypeId),
    structState: std.StringHashMap(u8),
    enumTypes: std.StringHashMap(TypeId),
    enumMembers: std.StringHashMap(TypeId),
    aliasDecls: std.StringHashMap(*const ast.AliasDecl),
    aliasIds: std.StringHashMap(TypeId),
    aliasState: std.StringHashMap(u8),
    constInts: std.StringHashMap(i64),
    funcs: std.ArrayList(FuncInfo) = .empty,
    funcByName: std.StringHashMap(std.ArrayList(usize)),
    globals: std.StringHashMap(VarInfo),
    scopes: std.ArrayList(Scope) = .empty,
    currentRet: ?TypeId = null,
    currentStage: types.Stage = .none,
    currentName: []const u8 = "",
    loopDepth: u32 = 0,
    switchDepth: u32 = 0,

    fn init(alloc: std.mem.Allocator, unit: *const ast.Unit, rep: *diag.Reporter) !Sema {
        return .{
            .alloc = alloc,
            .rep = rep,
            .unit = unit,
            .arena = try types.TypeArena.init(alloc),
            .structDecls = std.StringHashMap(*const ast.StructDecl).init(alloc),
            .structIds = std.StringHashMap(TypeId).init(alloc),
            .structState = std.StringHashMap(u8).init(alloc),
            .enumTypes = std.StringHashMap(TypeId).init(alloc),
            .enumMembers = std.StringHashMap(TypeId).init(alloc),
            .aliasDecls = std.StringHashMap(*const ast.AliasDecl).init(alloc),
            .aliasIds = std.StringHashMap(TypeId).init(alloc),
            .aliasState = std.StringHashMap(u8).init(alloc),
            .constInts = std.StringHashMap(i64).init(alloc),
            .funcByName = std.StringHashMap(std.ArrayList(usize)).init(alloc),
            .globals = std.StringHashMap(VarInfo).init(alloc),
        };
    }

    fn tyKind(self: *Sema, id: TypeId) types.Kind {
        return self.arena.get(id).kind;
    }

    fn elemScalar(self: *Sema, id: TypeId) Scalar {
        const t = self.arena.get(id).*;
        return switch (t.kind) {
            .bool_, .int_, .float_, .atomic => t.scalar,
            .vector => self.arena.get(t.elem).scalar,
            .matrix => self.arena.get(self.arena.get(t.elem).elem).scalar,
            else => .none,
        };
    }

    fn scalarId(self: *Sema, s: Scalar) TypeId {
        return self.arena.scalarType(s);
    }

    fn boolTy(self: *Sema) TypeId {
        return self.arena.boolTy();
    }

    fn f32Ty(self: *Sema) TypeId {
        return self.arena.f32Ty();
    }

    fn i32Ty(self: *Sema) TypeId {
        return self.arena.i32Ty();
    }

    fn u32Ty(self: *Sema) TypeId {
        return self.arena.u32Ty();
    }

    fn isNumericTy(self: *Sema, id: TypeId) bool {
        const k = self.tyKind(id);
        if (k == .atomic) return true;
        const s = self.elemScalar(id);
        return s.isNumeric();
    }

    fn isFloatTy(self: *Sema, id: TypeId) bool {
        return self.elemScalar(id).isFloat();
    }

    fn isIntTy(self: *Sema, id: TypeId) bool {
        const k = self.tyKind(id);
        if (k == .atomic) return true;
        const s = self.elemScalar(id);
        return s.isInt();
    }

    fn isBoolTy(self: *Sema, id: TypeId) bool {
        return self.elemScalar(id).isBool();
    }

    fn isVectorTy(self: *Sema, id: TypeId) bool {
        return self.tyKind(id) == .vector;
    }

    fn vectorLenOf(self: *Sema, id: TypeId) u32 {
        const t = self.arena.get(id).*;
        return if (t.kind == .vector) t.len else 0;
    }

    fn makeScalarOrVector(self: *Sema, elem: Scalar, len: u32) !TypeId {
        if (len == 0 or len == 1) return self.scalarId(elem);
        const e = self.scalarId(elem);
        return self.arena.vector(e, len);
    }

    fn makeLike(self: *Sema, id: TypeId, elem: Scalar) !TypeId {
        const t = self.arena.get(id).*;
        return switch (t.kind) {
            .bool_, .int_, .float_, .atomic => self.scalarId(elem),
            .vector => self.arena.vector(self.scalarId(elem), t.len),
            else => self.scalarId(elem),
        };
    }

    fn arithScalar(s: Scalar) Scalar {
        if (s == .bool_ or s == .none) return .i32;
        return s;
    }

    fn commonScalar(a_in: Scalar, b_in: Scalar) Scalar {
        const a = arithScalar(a_in);
        const b = arithScalar(b_in);
        if (a.isFloat() or b.isFloat()) {
            if (a == .f64 or b == .f64) return .f64;
            if (a == .f32 or b == .f32) return .f32;
            return .f16;
        }
        if (!a.isInt()) return b;
        if (!b.isInt()) return a;
        if (a.byteSize() > b.byteSize()) return a;
        if (b.byteSize() > a.byteSize()) return b;
        if (a.isSigned() and !b.isSigned()) return b;
        return a;
    }

    fn isConditionTy(self: *Sema, id: TypeId) bool {
        const k = self.tyKind(id);
        if (k == .bool_) return true;
        if (k == .int_ or k == .float_ or k == .atomic) return true;
        return false;
    }

    fn fail(self: *Sema, loc: diag.Loc, comptime fmt: []const u8, args: anytype) diag.CompileError {
        return self.rep.fail(loc, fmt, args);
    }

    fn stripNamespace(name: []const u8) []const u8 {
        const prefixes = [_][]const u8{ "metal::", "fast::", "precise::" };
        for (prefixes) |p| {
            if (std.mem.startsWith(u8, name, p)) return name[p.len..];
        }
        return name;
    }

    fn bitSize(self: *Sema, id: TypeId) u32 {
        const t = self.arena.get(id).*;
        return switch (t.kind) {
            .bool_, .int_, .float_, .atomic => t.scalar.byteSize() * 8,
            .vector => self.arena.get(t.elem).scalar.byteSize() * 8 * t.len,
            else => 0,
        };
    }

    fn typeName(self: *Sema, id: TypeId) []const u8 {
        const t = self.arena.get(id).*;
        return switch (t.kind) {
            .void_ => "void",
            .bool_ => "bool",
            .int_ => t.scalar.name(),
            .float_ => t.scalar.name(),
            .atomic => if (t.scalar == .i32) "atomic_int" else "atomic_uint",
            .vector => blk: {
                const e = self.arena.get(t.elem).scalar;
                const len = t.len;
                break :blk switch (len) {
                    2 => switch (e) {
                        .f32 => "float2",
                        .f16 => "half2",
                        .i32 => "int2",
                        .u32 => "uint2",
                        .bool_ => "bool2",
                        else => "vector",
                    },
                    3 => switch (e) {
                        .f32 => "float3",
                        .f16 => "half3",
                        .i32 => "int3",
                        .u32 => "uint3",
                        .bool_ => "bool3",
                        else => "vector",
                    },
                    else => switch (e) {
                        .f32 => "float4",
                        .f16 => "half4",
                        .i32 => "int4",
                        .u32 => "uint4",
                        .bool_ => "bool4",
                        else => "vector",
                    },
                };
            },
            .matrix => "matrix",
            .array => "array",
            .struct_ => t.name,
            .pointer => "pointer",
            .texture => "texture",
            .sampler => "sampler",
        };
    }

    // ---------- constant evaluation ----------

    fn evalConst(self: *Sema, e: *const ast.Expr) anyerror!i64 {
        switch (e.*) {
            .intLit => |lit| return parseIntLit(lit.text) catch return self.fail(lit.loc, "invalid integer literal '{s}'", .{lit.text}),
            .boolLit => |lit| return if (lit.value) 1 else 0,
            .charLit => |lit| return charValue(lit.text),
            .ident => |id| {
                if (self.constInts.get(id.name)) |v| return v;
                return self.fail(id.loc, "'{s}' is not a constant integer", .{id.name});
            },
            .unary => |u| {
                const v = try self.evalConst(u.operand);
                return switch (u.op) {
                    .neg => -v,
                    .plus => v,
                    .bitNot => ~v,
                    .logicalNot => if (v == 0) 1 else 0,
                    else => self.fail(u.loc, "operator '{s}' is not allowed in a constant expression", .{u.op.text()}),
                };
            },
            .binary => |b| {
                const l = try self.evalConst(b.lhs);
                const r = try self.evalConst(b.rhs);
                return switch (b.op) {
                    .add => l +% r,
                    .sub => l -% r,
                    .mul => l *% r,
                    .div => if (r == 0) return self.fail(b.loc, "division by zero in constant expression", .{}) else @divTrunc(l, r),
                    .mod => if (r == 0) return self.fail(b.loc, "division by zero in constant expression", .{}) else @rem(l, r),
                    .shl => l << @intCast(@as(u64, @bitCast(r)) & 63),
                    .shr => l >> @intCast(@as(u64, @bitCast(r)) & 63),
                    .bitAnd => l & r,
                    .bitOr => l | r,
                    .bitXor => l ^ r,
                    .eq => if (l == r) 1 else 0,
                    .ne => if (l != r) 1 else 0,
                    .lt => if (l < r) 1 else 0,
                    .gt => if (l > r) 1 else 0,
                    .le => if (l <= r) 1 else 0,
                    .ge => if (l >= r) 1 else 0,
                    .logicalAnd => if (l != 0 and r != 0) 1 else 0,
                    .logicalOr => if (l != 0 or r != 0) 1 else 0,
                };
            },
            .ternary => |t| {
                const c = try self.evalConst(t.cond);
                return if (c != 0) try self.evalConst(t.then) else try self.evalConst(t.else_);
            },
            .cast => |c| {
                return try self.evalConst(c.operand);
            },
            .sizeofType => |st| {
                const id = try self.resolveTypeBase(&st.ty);
                const t = self.arena.get(id).*;
                if (t.kind == .void_) return self.fail(st.loc, "sizeof(void) is not valid", .{});
                return @intCast(t.size);
            },
            else => return self.fail(e.getLoc(), "expression is not a constant integer", .{}),
        }
    }

    fn evalPositiveConst(self: *Sema, e: *const ast.Expr, what: []const u8) anyerror!u32 {
        const v = try self.evalConst(e);
        if (v <= 0 or v > 0xffffffff) {
            return self.fail(e.getLoc(), "{s} must be a positive 32 bit integer", .{what});
        }
        return @intCast(v);
    }

    fn tryConstInt(self: *Sema, e: *const ast.Expr) ?i64 {
        return self.evalConst(e) catch null;
    }

    // ---------- type resolution ----------

    fn templateTypeArg(self: *Sema, arg: ast.TemplateArg, loc: diag.Loc, what: []const u8) !TypeId {
        switch (arg) {
            .ty => |tr| return self.resolveTypeBase(&tr),
            else => return self.fail(loc, "{s} expects a type argument", .{what}),
        }
    }

    fn templateExprArg(self: *Sema, arg: ast.TemplateArg, loc: diag.Loc, what: []const u8) anyerror!u32 {
        switch (arg) {
            .expr => |e| return self.evalPositiveConst(e, what),
            else => return self.fail(loc, "{s} expects an integer argument", .{what}),
        }
    }

    fn resolveTypeBase(self: *Sema, tr: *const ast.TypeRef) anyerror!TypeId {
        const name = tr.base;
        var id: TypeId = 0;
        const byPointer = tr.ptrDepth > 0 or tr.isRef;

        if (types.builtinScalar(name)) |s| {
            id = self.scalarId(s);
        } else if (types.parseVecName(name)) |vn| {
            if (vn.scalar == .none) return self.fail(tr.loc, "invalid vector type '{s}'", .{name});
            const e = self.scalarId(vn.scalar);
            id = try self.arena.vector(e, vn.len);
        } else if (types.parseMatName(name)) |mn| {
            const colVec = try self.arena.vector(self.scalarId(mn.scalar), mn.rows);
            id = try self.arena.matrix(colVec, mn.cols);
        } else if (types.texInfo(name)) |ti| {
            const isDepth = std.mem.startsWith(u8, name, "depth");
            var sample: types.TexScalar = .f32;
            var access: types.TexAccess = if (isDepth) .sample else .sample;
            if (tr.templateArgs.len > 0) {
                const st = self.arena.get(try self.templateTypeArg(tr.templateArgs[0], tr.loc, name)).*;
                const sc = if (st.kind == .vector) self.arena.get(st.elem).scalar else st.scalar;
                sample = switch (sc) {
                    .f32 => .f32,
                    .f16 => .f16,
                    .i32 => .i32,
                    .u32 => .u32,
                    else => return self.fail(tr.loc, "texture '{s}' has invalid sample type '{s}'", .{ name, sc.name() }),
                };
            }
            if (tr.templateArgs.len > 1) {
                switch (tr.templateArgs[1]) {
                    .name => |n| {
                        if (std.mem.eql(u8, n, "access::sample")) {
                            access = .sample;
                        } else if (std.mem.eql(u8, n, "access::read")) {
                            access = .read;
                        } else if (std.mem.eql(u8, n, "access::write")) {
                            access = .write;
                        } else if (std.mem.eql(u8, n, "access::read_write")) {
                            access = .readWrite;
                        } else {
                            return self.fail(tr.loc, "invalid texture access qualifier '{s}'", .{n});
                        }
                    },
                    else => return self.fail(tr.loc, "texture '{s}' expects an access qualifier as the second argument", .{name}),
                }
            }
            if (access == .sample and (sample == .i32 or sample == .u32)) {
                return self.fail(tr.loc, "texture '{s}' with integer sample type cannot use sample access", .{name});
            }
            id = try self.arena.texture(ti.dim, sample, access);
        } else if (std.mem.eql(u8, name, "sampler")) {
            id = self.arena.sampler();
        } else if (std.mem.eql(u8, name, "atomic_uint")) {
            id = self.arena.atomic();
        } else if (std.mem.eql(u8, name, "atomic_int")) {
            id = self.arena.atomicInt();
        } else if (std.mem.eql(u8, name, "vec") or std.mem.eql(u8, name, "mat") or std.mem.eql(u8, name, "array")) {
            if (std.mem.eql(u8, name, "vec")) {
                if (tr.templateArgs.len != 2) return self.fail(tr.loc, "'vec' needs a scalar type and a length", .{});
                const elem = try self.templateTypeArg(tr.templateArgs[0], tr.loc, "vec");
                const et = self.arena.get(elem).*;
                if (et.kind == .vector or et.kind == .matrix or !self.arena.isScalar(elem)) {
                    return self.fail(tr.loc, "'vec' needs a scalar element type", .{});
                }
                const len = try self.templateExprArg(tr.templateArgs[1], tr.loc, "vec length");
                if (len < 2 or len > 4) return self.fail(tr.loc, "vector length must be between 2 and 4", .{});
                id = try self.arena.vector(elem, len);
            } else if (std.mem.eql(u8, name, "mat")) {
                if (tr.templateArgs.len != 3) return self.fail(tr.loc, "'mat' needs a scalar type, columns and rows", .{});
                const elem = try self.templateTypeArg(tr.templateArgs[0], tr.loc, "mat");
                const et = self.arena.get(elem).*;
                if (et.kind == .vector or et.kind == .matrix or !self.arena.isScalar(elem) or et.scalar == .bool_ or !et.scalar.isFloat()) {
                    return self.fail(tr.loc, "'mat' needs a floating point scalar element type", .{});
                }
                const cols = try self.templateExprArg(tr.templateArgs[1], tr.loc, "matrix columns");
                const rows = try self.templateExprArg(tr.templateArgs[2], tr.loc, "matrix rows");
                if (cols < 2 or cols > 4 or rows < 2 or rows > 4) {
                    return self.fail(tr.loc, "matrix dimensions must be between 2 and 4", .{});
                }
                const colVec = try self.arena.vector(elem, rows);
                id = try self.arena.matrix(colVec, cols);
            } else {
                if (tr.templateArgs.len != 2) return self.fail(tr.loc, "'array' needs a type and a length", .{});
                const elem = try self.templateTypeArg(tr.templateArgs[0], tr.loc, "array");
                const len = try self.templateExprArg(tr.templateArgs[1], tr.loc, "array length");
                id = try self.arena.array(elem, len);
            }
        } else if (self.structIds.get(name)) |sid| {
            if (!byPointer) try self.ensureStruct(name);
            id = sid;
        } else if (self.enumTypes.get(name)) |eid| {
            id = eid;
        } else if (self.aliasDecls.contains(name)) {
            id = try self.resolveAlias(name);
        } else {
            return self.fail(tr.loc, "unknown type '{s}'", .{name});
        }

        const space = tr.quals.space orelse .function;
        var p: u32 = 0;
        while (p < tr.ptrDepth) : (p += 1) {
            id = try self.arena.pointer(id, space);
        }
        if (tr.isRef) id = try self.arena.pointer(id, space);
        return id;
    }

    fn resolveAlias(self: *Sema, name: []const u8) anyerror!TypeId {
        if (self.aliasIds.get(name)) |id| return id;
        const st = self.aliasState.get(name) orelse 0;
        if (st == 1) return self.fail(.{}, "recursive type alias '{s}'", .{name});
        try self.aliasState.put(name, 1);
        const ad = self.aliasDecls.get(name).?;
        const id = try self.resolveTypeBase(&ad.ty);
        try self.aliasState.put(name, 2);
        try self.aliasIds.put(name, id);
        return id;
    }

    fn resolveTypeWithDims(self: *Sema, tr: *const ast.TypeRef, dims: []const *ast.Expr) anyerror!TypeId {
        var id = try self.resolveTypeBase(tr);
        var i: usize = dims.len;
        while (i > 0) {
            i -= 1;
            const n = try self.evalPositiveConst(dims[i], "array length");
            id = try self.arena.array(id, n);
        }
        return id;
    }

    fn ensureStruct(self: *Sema, name: []const u8) anyerror!void {
        const statePtr = self.structState.getPtr(name) orelse return;
        if (statePtr.* == 2) return;
        const decl = self.structDecls.get(name).?;
        if (statePtr.* == 1) {
            return self.fail(decl.loc, "struct '{s}' contains itself by value", .{name});
        }
        statePtr.* = 1;
        const sid = self.structIds.get(name).?;
        var fields: std.ArrayList(types.Field) = .empty;
        for (decl.fields) |f| {
            const fty = try self.resolveTypeWithDims(&f.ty, f.arrayDims);
            if (self.tyKind(fty) == .void_) return self.fail(f.loc, "field '{s}' cannot have type void", .{f.name});
            for (fields.items) |prev| {
                if (std.mem.eql(u8, prev.name, f.name)) {
                    return self.fail(f.loc, "duplicate field '{s}' in struct '{s}'", .{ f.name, name });
                }
            }
            try fields.append(self.alloc, .{
                .name = f.name,
                .ty = fty,
                .attrs = f.attrs,
                .offset = 0,
            });
        }
        const owned = try fields.toOwnedSlice(self.alloc);
        self.arena.finishStruct(sid, owned) catch |err| switch (err) {
            error.UnsizedArrayNotLast => return self.fail(decl.loc, "unsized array field must be last in struct '{s}'", .{name}),
        };
        // structState pointer may be stale after recursive resolutions, fetch again.
        self.structState.put(name, 2) catch return error.OutOfMemory;
    }

    // ---------- identifier, scope and variable lookup ----------

    fn lookupVar(self: *Sema, name: []const u8) ?VarInfo {
        var i: usize = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |v| return v;
        }
        return self.globals.get(name);
    }

    fn declareVar(self: *Sema, name: []const u8, info: VarInfo, loc: diag.Loc) !void {
        if (self.scopes.items.len == 0) return self.fail(loc, "internal error: no active scope", .{});
        const scope = &self.scopes.items[self.scopes.items.len - 1];
        if (scope.contains(name)) return self.fail(loc, "redeclaration of '{s}'", .{name});
        try scope.put(name, info);
    }

    fn pushScope(self: *Sema) !void {
        try self.scopes.append(self.alloc, Scope.init(self.alloc));
    }

    fn popScope(self: *Sema) void {
        _ = self.scopes.pop();
    }

    fn resolveIdent(self: *Sema, name: []const u8, loc: diag.Loc) anyerror!TypeId {
        if (self.lookupVar(name)) |v| return v.ty;
        if (self.enumMembers.get(name)) |t| return t;
        if (self.constInts.contains(name)) return self.i32Ty();
        if (std.mem.startsWith(u8, name, "mem_flags::")) return self.u32Ty();
        if (std.mem.startsWith(u8, name, "memory_order_")) return self.u32Ty();
        if (std.mem.startsWith(u8, name, "access::")) return self.u32Ty();
        const samplerPrefixes = [_][]const u8{ "coord::", "address::", "filter::", "mip_filter::", "border_color::", "compare_func::", "s_address::", "s_filter::", "s_coord::" };
        for (samplerPrefixes) |p| {
            if (std.mem.startsWith(u8, name, p)) return self.u32Ty();
        }
        if (std.mem.startsWith(u8, name, "metal::")) {
            const rest = name["metal::".len..];
            if (self.lookupVar(rest)) |v| return v.ty;
            if (self.constInts.contains(rest)) return self.i32Ty();
        }
        return self.fail(loc, "use of undeclared identifier '{s}'", .{name});
    }

    fn isLValue(self: *Sema, e: *const ast.Expr) bool {
        switch (e.*) {
            .ident => |id| return self.lookupVar(id.name) != null,
            .member => |m| return self.isLValue(m.base),
            .index => |ix| {
                const bt = self.inferExprType(ix.base) catch return false;
                if (self.tyKind(bt) == .pointer) return true;
                return self.isLValue(ix.base);
            },
            .unary => |u| return u.op == .deref,
            else => return false,
        }
    }

    fn isConstLValue(self: *Sema, e: *const ast.Expr) bool {
        switch (e.*) {
            .ident => |id| {
                if (self.lookupVar(id.name)) |v| return v.isConst;
                return false;
            },
            .member => |m| return self.isConstLValue(m.base),
            .index => |ix| return self.isConstLValue(ix.base),
            else => return false,
        }
    }

    // Lightweight type inference used only for lvalue checks. Errors are ignored by callers.
    fn inferExprType(self: *Sema, e: *const ast.Expr) anyerror!TypeId {
        return switch (e.*) {
            .ident => |id| self.resolveIdent(id.name, id.loc),
            .member => |m| blk: {
                const bt = try self.inferExprType(m.base);
                break :blk try self.memberType(bt, m.name, m.loc);
            },
            .index => |ix| blk: {
                const bt = try self.inferExprType(ix.base);
                break :blk try self.indexResultType(bt, ix.loc);
            },
            .unary => |u| if (u.op == .deref) blk: {
                const ot = try self.inferExprType(u.operand);
                if (self.tyKind(ot) != .pointer) return self.fail(u.loc, "cannot dereference non pointer type", .{});
                break :blk self.arena.get(ot).elem;
            } else self.f32Ty(),
            else => self.f32Ty(),
        };
    }

    fn lvalueSpace(self: *Sema, e: *const ast.Expr) types.AddrSpace {
        switch (e.*) {
            .ident => |id| {
                if (self.lookupVar(id.name)) |v| {
                    const t = self.arena.get(v.ty).*;
                    if (t.kind == .pointer) return t.space;
                }
                return .function;
            },
            .index => |ix| {
                const bt = self.inferExprType(ix.base) catch return .function;
                const t = self.arena.get(bt).*;
                if (t.kind == .pointer) return t.space;
                if (t.kind == .array) return self.lvalueSpace(ix.base);
                return self.lvalueSpace(ix.base);
            },
            .member => |m| return self.lvalueSpace(m.base),
            .unary => |u| {
                if (u.op == .deref) {
                    const ot = self.inferExprType(u.operand) catch return .function;
                    const t = self.arena.get(ot).*;
                    if (t.kind == .pointer) return t.space;
                }
                return .function;
            },
            else => return .function,
        }
    }

    // ---------- conversions and expression typing ----------

    fn canImplicitConvert(self: *Sema, from: TypeId, to: TypeId) bool {
        if (from == to) return true;
        const ft = self.arena.get(from).*;
        const tt = self.arena.get(to).*;
        if (ft.kind == .void_ or tt.kind == .void_) return false;
        if (ft.kind == .pointer and tt.kind == .pointer) {
            if (ft.space != tt.space and tt.space != .function) return false;
            return ft.elem == tt.elem;
        }
        if (ft.kind == .array and tt.kind == .pointer) {
            return ft.elem == tt.elem;
        }
        if (ft.kind == .pointer and tt.kind == .array) return false;
        if (ft.kind == .struct_ or tt.kind == .struct_) return from == to;
        if (ft.kind == .texture or tt.kind == .texture) return from == to;
        if (ft.kind == .sampler or tt.kind == .sampler) return from == to;
        if (ft.kind == .atomic or tt.kind == .atomic) {
            if (ft.kind == .atomic and tt.kind == .atomic) return true;
            return false;
        }
        // numeric and bool shapes
        const fv = ft.kind == .vector;
        const tv = tt.kind == .vector;
        if (fv and tv) {
            if (ft.len != tt.len) return false;
            const fs = self.elemScalar(from);
            const ts = self.elemScalar(to);
            return scalarConv(fs, ts);
        }
        if (fv != tv) return false;
        // scalar to scalar, or matrix to matrix
        if (ft.kind == .matrix and tt.kind == .matrix) {
            const fc = ft.len;
            const tc = tt.len;
            if (fc != tc) return false;
            const fr = self.arena.get(ft.elem).len;
            const tr = self.arena.get(tt.elem).len;
            if (fr != tr) return false;
            return scalarConv(self.elemScalar(from), self.elemScalar(to));
        }
        if (ft.kind == .matrix or tt.kind == .matrix) return false;
        return scalarConv(self.elemScalar(from), self.elemScalar(to));
    }

    fn checkCondition(self: *Sema, e: *const ast.Expr, what: []const u8) anyerror!void {
        const ty = try self.checkExpr(e);
        if (!self.isConditionTy(ty)) {
            return self.fail(e.getLoc(), "{s} must have a scalar bool or numeric type, found '{s}'", .{ what, self.typeName(ty) });
        }
    }

    fn checkInitializer(self: *Sema, e: *const ast.Expr, target: TypeId) anyerror!void {
        if (e.* == .initList) {
            const il = e.initList;
            const tt = self.arena.get(target).*;
            switch (tt.kind) {
                .array => {
                    if (il.elems.len > tt.len) {
                        return self.fail(il.loc, "too many initializers for array of length {d}", .{tt.len});
                    }
                    for (il.elems) |el| try self.checkInitializer(el, tt.elem);
                    return;
                },
                .struct_ => {
                    if (il.elems.len != tt.fields.len) {
                        return self.fail(il.loc, "initializer list for struct '{s}' needs {d} values, found {d}", .{ tt.name, tt.fields.len, il.elems.len });
                    }
                    for (il.elems, 0..) |el, idx| try self.checkInitializer(el, tt.fields[idx].ty);
                    return;
                },
                .vector, .matrix => {
                    const cap = if (tt.kind == .vector) tt.len else blk: {
                        const rows = self.arena.get(tt.elem).len;
                        break :blk rows * tt.len;
                    };
                    if (il.elems.len > cap) {
                        return self.fail(il.loc, "too many initializers, expected at most {d}", .{cap});
                    }
                    var comps: u32 = 0;
                    for (il.elems) |el| {
                        const ety = try self.checkExpr(el);
                        if (!self.isNumericTy(ety) and !self.isBoolTy(ety)) {
                            return self.fail(el.getLoc(), "initializer element must be numeric", .{});
                        }
                        const l = if (self.tyKind(ety) == .vector) self.vectorLenOf(ety) else 1;
                        comps += l;
                    }
                    if (comps > cap) return self.fail(il.loc, "too many components in initializer list", .{});
                    return;
                },
                else => return self.fail(il.loc, "initializer list cannot initialize type '{s}'", .{self.typeName(target)}),
            }
        }
        const from = try self.checkExpr(e);
        if (!self.canImplicitConvert(from, target)) {
            return self.fail(e.getLoc(), "cannot convert value of type '{s}' to '{s}'", .{ self.typeName(from), self.typeName(target) });
        }
    }

    fn commonNumericType(self: *Sema, lhs: TypeId, rhs: TypeId, loc: diag.Loc) anyerror!TypeId {
        const lt = self.arena.get(lhs).*;
        const rt = self.arena.get(rhs).*;
        if (!self.isNumericTy(lhs) and !self.isBoolTy(lhs)) return self.fail(loc, "expected numeric operand, found '{s}'", .{self.typeName(lhs)});
        if (!self.isNumericTy(rhs) and !self.isBoolTy(rhs)) return self.fail(loc, "expected numeric operand, found '{s}'", .{self.typeName(rhs)});
        const lv = if (lt.kind == .vector) lt.len else 0;
        const rv = if (rt.kind == .vector) rt.len else 0;
        if (lv != 0 and rv != 0 and lv != rv) {
            return self.fail(loc, "vector size mismatch between '{s}' and '{s}'", .{ self.typeName(lhs), self.typeName(rhs) });
        }
        const len: u32 = if (lv != 0) lv else rv;
        const sc = commonScalar(self.elemScalar(lhs), self.elemScalar(rhs));
        return try self.makeScalarOrVector(sc, len);
    }

    fn checkUnary(self: *Sema, e: *const ast.Expr) anyerror!TypeId {
        const u = e.unary;
        const ot = try self.checkExpr(u.operand);
        const k = self.tyKind(ot);
        switch (u.op) {
            .neg, .plus => {
                if (!self.isNumericTy(ot) and !self.isBoolTy(ot)) return self.fail(u.loc, "operator '{s}' requires a numeric operand", .{u.op.text()});
                if (u.op == .neg and k == .atomic) return self.fail(u.loc, "cannot negate an atomic value", .{});
                return ot;
            },
            .logicalNot => {
                if (self.isBoolTy(ot) and (k == .bool_ or k == .vector)) {
                    if (k == .vector) return try self.arena.vector(self.boolTy(), self.vectorLenOf(ot));
                    return self.boolTy();
                }
                if (self.isNumericTy(ot) and k != .matrix) {
                    if (k == .vector) return try self.arena.vector(self.boolTy(), self.vectorLenOf(ot));
                    return self.boolTy();
                }
                return self.fail(u.loc, "operator '!' requires a bool or numeric operand", .{});
            },
            .bitNot => {
                if ((self.isIntTy(ot) or self.isBoolTy(ot)) and (k == .int_ or k == .bool_ or k == .vector or k == .atomic)) return ot;
                return self.fail(u.loc, "operator '~' requires an integer operand", .{});
            },
            .preInc, .preDec, .postInc, .postDec => {
                if (self.isNumericTy(ot) or self.isBoolTy(ot)) {
                    if (k == .matrix or k == .atomic) return self.fail(u.loc, "operator '{s}' cannot be applied to '{s}'", .{ u.op.text(), self.typeName(ot) });
                } else if (k != .pointer) {
                    return self.fail(u.loc, "operator '{s}' requires a numeric or pointer operand", .{u.op.text()});
                }
                if (!self.isLValue(u.operand)) return self.fail(u.loc, "operand of '{s}' must be an lvalue", .{u.op.text()});
                if (self.isConstLValue(u.operand)) return self.fail(u.loc, "cannot modify a const value", .{});
                return ot;
            },
            .deref => {
                if (k == .pointer) return self.arena.get(ot).elem;
                return self.fail(u.loc, "cannot dereference a value of type '{s}'", .{self.typeName(ot)});
            },
            .addrOf => {
                if (!self.isLValue(u.operand)) return self.fail(u.loc, "operand of '&' must be an lvalue", .{});
                if (self.arena.get(ot).kind == .pointer) {
                    const sp = self.arena.get(ot).space;
                    return try self.arena.pointer(ot, sp);
                }
                return try self.arena.pointer(ot, self.lvalueSpace(u.operand));
            },
        }
    }

    fn checkComparison(self: *Sema, op: ast.BinaryOp, lhs: TypeId, rhs: TypeId, loc: diag.Loc) anyerror!TypeId {
        const lk = self.tyKind(lhs);
        const rk = self.tyKind(rhs);
        if (lk == .matrix or rk == .matrix) return self.fail(loc, "comparison operators do not accept matrix operands", .{});
        if (lk == .pointer or rk == .pointer) {
            if (lk != rk) return self.fail(loc, "cannot compare '{s}' with '{s}'", .{ self.typeName(lhs), self.typeName(rhs) });
            if (op != .eq and op != .ne) return self.fail(loc, "pointer comparison only supports '==' and '!='", .{});
            return self.boolTy();
        }
        if (lk == .struct_ or rk == .struct_ or lk == .array or rk == .array or lk == .texture or rk == .texture or lk == .sampler or rk == .sampler) {
            return self.fail(loc, "cannot compare values of type '{s}' and '{s}'", .{ self.typeName(lhs), self.typeName(rhs) });
        }
        const lv = if (lk == .vector) self.vectorLenOf(lhs) else 0;
        const rv = if (rk == .vector) self.vectorLenOf(rhs) else 0;
        if (lv != 0 and rv != 0 and lv != rv) {
            return self.fail(loc, "vector size mismatch between '{s}' and '{s}'", .{ self.typeName(lhs), self.typeName(rhs) });
        }
        const len: u32 = if (lv != 0) lv else rv;
        if (len == 0) return self.boolTy();
        return try self.arena.vector(self.boolTy(), len);
    }

    fn checkMatrixArith(self: *Sema, op: ast.BinaryOp, lhs: TypeId, rhs: TypeId, loc: diag.Loc) anyerror!TypeId {
        const lt = self.arena.get(lhs).*;
        const rt = self.arena.get(rhs).*;
        const lIsM = lt.kind == .matrix;
        const rIsM = rt.kind == .matrix;
        if (!lIsM and !rIsM) return 0;

        const rowsOf = struct {
            fn f(arena: *const types.TypeArena, id: TypeId) u32 {
                return arena.get(arena.get(id).elem).len;
            }
        }.f;
        const colsOf = struct {
            fn f(arena: *const types.TypeArena, id: TypeId) u32 {
                return arena.get(id).len;
            }
        }.f;

        if (op == .mul) {
            if (lIsM and rIsM) {
                const lc = colsOf(&self.arena, lhs);
                const lr = rowsOf(&self.arena, lhs);
                const rc = colsOf(&self.arena, rhs);
                const rr = rowsOf(&self.arena, rhs);
                if (lc != rr) return self.fail(loc, "matrix dimensions do not match for multiplication", .{});
                const sc = commonScalar(self.elemScalar(lhs), self.elemScalar(rhs));
                const colVec = try self.arena.vector(self.scalarId(sc), lr);
                return try self.arena.matrix(colVec, rc);
            }
            if (lIsM and rt.kind == .vector) {
                const lc = colsOf(&self.arena, lhs);
                const lr = rowsOf(&self.arena, lhs);
                if (lc != rt.len) return self.fail(loc, "matrix and vector dimensions do not match for multiplication", .{});
                const sc = commonScalar(self.elemScalar(lhs), self.elemScalar(rhs));
                return try self.arena.vector(self.scalarId(sc), lr);
            }
            if (lt.kind == .vector and rIsM) {
                const rr = rowsOf(&self.arena, rhs);
                const rc = colsOf(&self.arena, rhs);
                if (lt.len != rr) return self.fail(loc, "vector and matrix dimensions do not match for multiplication", .{});
                const sc = commonScalar(self.elemScalar(lhs), self.elemScalar(rhs));
                return try self.arena.vector(self.scalarId(sc), rc);
            }
            // matrix times scalar or scalar times matrix
            if (lIsM and (rt.kind == .int_ or rt.kind == .float_ or rt.kind == .bool_ or rt.kind == .atomic)) {
                const sc = commonScalar(self.elemScalar(lhs), self.elemScalar(rhs));
                return try self.makeLike(lhs, sc);
            }
            if ((lt.kind == .int_ or lt.kind == .float_ or lt.kind == .bool_ or lt.kind == .atomic) and rIsM) {
                const sc = commonScalar(self.elemScalar(lhs), self.elemScalar(rhs));
                return try self.makeLike(rhs, sc);
            }
            return self.fail(loc, "invalid operands to '*'", .{});
        }
        if (lIsM and rIsM) {
            if (colsOf(&self.arena, lhs) != colsOf(&self.arena, rhs) or rowsOf(&self.arena, lhs) != rowsOf(&self.arena, rhs)) {
                return self.fail(loc, "matrix dimensions do not match", .{});
            }
            const sc = commonScalar(self.elemScalar(lhs), self.elemScalar(rhs));
            return try self.makeLike(lhs, sc);
        }
        if (lIsM and (rt.kind == .int_ or rt.kind == .float_ or rt.kind == .bool_ or rt.kind == .atomic)) {
            const sc = commonScalar(self.elemScalar(lhs), self.elemScalar(rhs));
            return try self.makeLike(lhs, sc);
        }
        if (rIsM and (lt.kind == .int_ or lt.kind == .float_ or lt.kind == .bool_ or lt.kind == .atomic)) {
            const sc = commonScalar(self.elemScalar(lhs), self.elemScalar(rhs));
            return try self.makeLike(rhs, sc);
        }
        return self.fail(loc, "invalid matrix operation", .{});
    }

    fn checkBinary(self: *Sema, e: *const ast.Expr) anyerror!TypeId {
        const b = e.binary;
        const lhs = try self.checkExpr(b.lhs);
        const rhs = try self.checkExpr(b.rhs);
        switch (b.op) {
            .logicalAnd, .logicalOr => {
                if (!self.isConditionTy(lhs) or !self.isConditionTy(rhs)) {
                    return self.fail(b.loc, "operator '{s}' requires scalar bool or numeric operands", .{b.op.text()});
                }
                return self.boolTy();
            },
            .eq, .ne, .lt, .gt, .le, .ge => return self.checkComparison(b.op, lhs, rhs, b.loc),
            else => {},
        }
        const lk = self.tyKind(lhs);
        const rk = self.tyKind(rhs);
        if (lk == .matrix or rk == .matrix) {
            if (b.op == .bitAnd or b.op == .bitOr or b.op == .bitXor or b.op == .shl or b.op == .shr or b.op == .mod) {
                return self.fail(b.loc, "operator '{s}' is not valid for matrices", .{b.op.text()});
            }
            return self.checkMatrixArith(b.op, lhs, rhs, b.loc);
        }
        if (lk == .pointer or rk == .pointer) {
            if (b.op == .add or b.op == .sub) {
                if (lk == .pointer and self.isIntTy(rhs)) return lhs;
                if (b.op == .add and self.isIntTy(lhs) and rk == .pointer) return rhs;
                if (b.op == .sub and lk == .pointer and rk == .pointer) return self.i32Ty();
            }
            return self.fail(b.loc, "invalid pointer arithmetic", .{});
        }
        if (lk == .struct_ or rk == .struct_ or lk == .array or rk == .array or lk == .texture or rk == .texture or lk == .sampler or rk == .sampler) {
            return self.fail(b.loc, "operator '{s}' cannot be applied to '{s}' and '{s}'", .{ b.op.text(), self.typeName(lhs), self.typeName(rhs) });
        }
        switch (b.op) {
            .bitAnd, .bitOr, .bitXor => {
                const lInt = self.isIntTy(lhs) or self.isBoolTy(lhs);
                const rInt = self.isIntTy(rhs) or self.isBoolTy(rhs);
                if (!lInt or !rInt) return self.fail(b.loc, "operator '{s}' requires integer operands", .{b.op.text()});
                if (self.isBoolTy(lhs) and self.isBoolTy(rhs)) {
                    if (lk == .vector or rk == .vector) {
                        const len: u32 = if (lk == .vector) self.vectorLenOf(lhs) else self.vectorLenOf(rhs);
                        return try self.arena.vector(self.boolTy(), len);
                    }
                    return self.boolTy();
                }
                return self.commonNumericType(lhs, rhs, b.loc);
            },
            .shl, .shr => {
                if (!self.isIntTy(lhs) or !self.isIntTy(rhs)) return self.fail(b.loc, "operator '{s}' requires integer operands", .{b.op.text()});
                return lhs;
            },
            .mod => {
                if (!self.isIntTy(lhs) or !self.isIntTy(rhs)) return self.fail(b.loc, "operator '%' requires integer operands", .{});
                return self.commonNumericType(lhs, rhs, b.loc);
            },
            else => return self.commonNumericType(lhs, rhs, b.loc),
        }
    }

    fn swizzleInfo(self: *Sema, name: []const u8, baseLen: u32, loc: diag.Loc) !u32 {
        if (name.len == 0 or name.len > 4) return self.fail(loc, "invalid swizzle '.{s}'", .{name});
        var group: u8 = 0;
        for (name) |c| {
            const idx: u8 = switch (c) {
                'x', 'r', 's' => 0,
                'y', 'g', 't' => 1,
                'z', 'b', 'p' => 2,
                'w', 'a', 'q' => 3,
                else => return self.fail(loc, "invalid swizzle component '{c}' in '.{s}'", .{ c, name }),
            };
            const g: u8 = switch (c) {
                'x', 'y', 'z', 'w' => 1,
                'r', 'g', 'b', 'a' => 2,
                else => 3,
            };
            if (group == 0) group = g else if (group != g) return self.fail(loc, "swizzle '.{s}' mixes component sets", .{name});
            if (@as(u32, idx) >= baseLen) return self.fail(loc, "swizzle '.{s}' is out of range for a vector of length {d}", .{ name, baseLen });
        }
        return @intCast(name.len);
    }

    fn memberType(self: *Sema, baseTy: TypeId, name: []const u8, loc: diag.Loc) anyerror!TypeId {
        var bt = self.arena.get(baseTy).*;
        if (bt.kind == .pointer) bt = self.arena.get(bt.elem).*;
        switch (bt.kind) {
            .struct_ => {
                for (bt.fields) |f| {
                    if (std.mem.eql(u8, f.name, name)) return f.ty;
                }
                return self.fail(loc, "struct '{s}' has no member named '{s}'", .{ bt.name, name });
            },
            .vector => {
                const len = try self.swizzleInfo(name, bt.len, loc);
                const sc = self.arena.get(bt.elem).scalar;
                return try self.makeScalarOrVector(sc, len);
            },
            else => return self.fail(loc, "type '{s}' has no member named '{s}'", .{ self.typeName(baseTy), name }),
        }
    }

    fn indexResultType(self: *Sema, baseTy: TypeId, loc: diag.Loc) anyerror!TypeId {
        const t = self.arena.get(baseTy).*;
        return switch (t.kind) {
            .array, .pointer => t.elem,
            .vector => t.elem,
            .matrix => t.elem,
            else => self.fail(loc, "cannot index a value of type '{s}'", .{self.typeName(baseTy)}),
        };
    }

    fn checkSwizzleAssign(self: *Sema, lhs: *const ast.Expr, loc: diag.Loc) anyerror!void {
        if (lhs.* != .member) return;
        const m = lhs.member;
        const bt = try self.checkExpr(m.base);
        if (self.tyKind(bt) != .vector) return;
        if (m.name.len < 2) return;
        var i: usize = 0;
        while (i < m.name.len) : (i += 1) {
            var j = i + 1;
            while (j < m.name.len) : (j += 1) {
                if (m.name[i] == m.name[j]) return self.fail(loc, "swizzle '.{s}' assigns the same component more than once", .{m.name});
            }
        }
    }

    fn checkAssign(self: *Sema, e: *const ast.Expr) anyerror!TypeId {
        const a = e.assign;
        const lhs = try self.checkExpr(a.lhs);
        if (!self.isLValue(a.lhs)) return self.fail(a.loc, "left side of assignment is not assignable", .{});
        if (self.isConstLValue(a.lhs)) return self.fail(a.loc, "cannot assign to a const value", .{});
        try self.checkSwizzleAssign(a.lhs, a.loc);
        if (a.op == .assign) {
            try self.checkInitializer(a.rhs, lhs);
        } else {
            if (self.tyKind(lhs) == .pointer) {
                if (a.op != .add and a.op != .sub) return self.fail(a.loc, "operator '{s}' cannot be applied to a pointer", .{a.op.text()});
                const pstep = try self.checkExpr(a.rhs);
                if (!self.isIntTy(pstep)) return self.fail(a.loc, "pointer arithmetic requires an integer operand", .{});
                return lhs;
            }
            const rhs = try self.checkExpr(a.rhs);
            const bop: ast.BinaryOp = switch (a.op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
                .div => .div,
                .mod => .mod,
                .shl => .shl,
                .shr => .shr,
                .bitAnd => .bitAnd,
                .bitOr => .bitOr,
                .bitXor => .bitXor,
                .assign => unreachable,
            };
            const dummy = ast.Expr{ .binary = .{ .loc = a.loc, .op = bop, .lhs = a.lhs, .rhs = a.rhs } };
            const res = try self.checkBinary(&dummy);
            if (!self.canImplicitConvert(res, lhs)) {
                return self.fail(a.loc, "cannot apply '{s}' to '{s}' and '{s}'", .{ a.op.text(), self.typeName(lhs), self.typeName(rhs) });
            }
        }
        return lhs;
    }

    fn checkTernary(self: *Sema, e: *const ast.Expr) anyerror!TypeId {
        const t = e.ternary;
        try self.checkCondition(t.cond, "ternary condition");
        const a = try self.checkExpr(t.then);
        const b = try self.checkExpr(t.else_);
        if (a == b) return a;
        if (self.canImplicitConvert(a, b) and self.canImplicitConvert(b, a)) return a;
        if (self.canImplicitConvert(a, b)) return b;
        if (self.canImplicitConvert(b, a)) return a;
        if (self.isNumericTy(a) and self.isNumericTy(b) and self.tyKind(a) != .matrix and self.tyKind(b) != .matrix) {
            return self.commonNumericType(a, b, t.loc);
        }
        return self.fail(t.loc, "incompatible branch types '{s}' and '{s}' in ternary expression", .{ self.typeName(a), self.typeName(b) });
    }

    fn checkCast(self: *Sema, e: *const ast.Expr) anyerror!TypeId {
        const c = e.cast;
        const target = try self.resolveTypeBase(&c.ty);
        const from = try self.checkExpr(c.operand);
        const tk = self.tyKind(target);
        const fk = self.tyKind(from);
        if (c.is_bitcast) {
            const allowed = struct {
                fn f(k: types.Kind) bool {
                    return k == .bool_ or k == .int_ or k == .float_ or k == .vector;
                }
            }.f;
            if (!allowed(fk) or !allowed(tk)) {
                return self.fail(c.loc, "as_type cannot reinterpret between '{s}' and '{s}'", .{ self.typeName(from), self.typeName(target) });
            }
            const fb = self.bitSize(from);
            const tb = self.bitSize(target);
            if (fb != tb) {
                return self.fail(c.loc, "as_type requires equal sizes: '{s}' is {d} bits and '{s}' is {d} bits", .{ self.typeName(from), fb, self.typeName(target), tb });
            }
            return target;
        }
        if (tk == .void_) return target;
        if (tk == .struct_ or fk == .struct_ or tk == .array or fk == .array or tk == .texture or fk == .texture or tk == .sampler or fk == .sampler) {
            return self.fail(c.loc, "invalid cast from '{s}' to '{s}'", .{ self.typeName(from), self.typeName(target) });
        }
        if (tk == .pointer or fk == .pointer) {
            if (tk == .pointer and fk == .pointer) return target;
            return self.fail(c.loc, "invalid pointer cast from '{s}' to '{s}'", .{ self.typeName(from), self.typeName(target) });
        }
        const fv = if (fk == .vector) self.vectorLenOf(from) else 0;
        const tv = if (tk == .vector) self.vectorLenOf(target) else 0;
        if (fv != 0 and tv != 0 and fv != tv) {
            return self.fail(c.loc, "cannot cast between vectors of different lengths", .{});
        }
        if ((fv == 0) != (tv == 0)) {
            return self.fail(c.loc, "cannot cast between scalar and vector types", .{});
        }
        if (tk == .matrix or fk == .matrix) {
            if (tk != .matrix or fk != .matrix) return self.fail(c.loc, "invalid matrix cast from '{s}' to '{s}'", .{ self.typeName(from), self.typeName(target) });
            if (self.arena.get(target).len != self.arena.get(from).len or self.arena.get(self.arena.get(target).elem).len != self.arena.get(self.arena.get(from).elem).len) {
                return self.fail(c.loc, "cannot cast between matrices of different dimensions", .{});
            }
        }
        return target;
    }

    // ---------- builtin functions ----------

    fn argsTypes(self: *Sema, args: []*ast.Expr, loc: diag.Loc, min: usize, max: usize, name: []const u8) anyerror![]TypeId {
        _ = loc;
        _ = name;
        _ = min;
        _ = max;
        var list: std.ArrayList(TypeId) = .empty;
        for (args) |a| try list.append(self.alloc, try self.checkExpr(a));
        return list.items;
    }

    fn requireArgCount(self: *Sema, args: []*ast.Expr, loc: diag.Loc, min: usize, max: usize, name: []const u8) anyerror!void {
        if (args.len < min or args.len > max) {
            if (min == max) {
                return self.fail(loc, "function '{s}' expects {d} arguments, found {d}", .{ name, min, args.len });
            }
            return self.fail(loc, "function '{s}' expects between {d} and {d} arguments, found {d}", .{ name, min, max, args.len });
        }
    }

    fn firstArgType(self: *Sema, args: []*ast.Expr) anyerror!TypeId {
        if (args.len == 0) return 0;
        return try self.checkExpr(args[0]);
    }

    fn boolShape(self: *Sema, ty: TypeId) !TypeId {
        if (self.tyKind(ty) == .vector) return try self.arena.vector(self.boolTy(), self.vectorLenOf(ty));
        return self.boolTy();
    }

    fn checkBuiltinCall(self: *Sema, rawName: []const u8, args: []*ast.Expr, loc: diag.Loc) anyerror!?TypeId {
        const name = stripNamespace(rawName);

        if (std.mem.eql(u8, name, "discard_fragment")) {
            try self.requireArgCount(args, loc, 0, 0, name);
            if (self.currentStage != .fragment) return self.fail(loc, "discard_fragment can only be used in a fragment function", .{});
            return self.arena.voidTy();
        }
        if (std.mem.eql(u8, name, "threadgroup_barrier") or std.mem.eql(u8, name, "simdgroup_barrier")) {
            try self.requireArgCount(args, loc, 1, 1, name);
            if (std.mem.eql(u8, name, "threadgroup_barrier") and self.currentStage != .kernel) {
                return self.fail(loc, "threadgroup_barrier can only be used in a kernel function", .{});
            }
            _ = try self.checkExpr(args[0]);
            return self.arena.voidTy();
        }
        if (std.mem.startsWith(u8, name, "atomic_")) {
            try self.requireArgCount(args, loc, 2, 6, name);
            const first = try self.firstArgType(args);
            var result: TypeId = self.u32Ty();
            const ft = self.arena.get(first).*;
            if (ft.kind == .pointer) {
                const pt = self.arena.get(ft.elem).*;
                if (pt.kind == .atomic) result = self.scalarId(pt.scalar) else result = ft.elem;
            }
            if (std.mem.eql(u8, name, "atomic_store_explicit")) return self.arena.voidTy();
            if (std.mem.eql(u8, name, "atomic_compare_exchange_weak_explicit") or std.mem.eql(u8, name, "atomic_compare_exchange_strong_explicit")) return self.boolTy();
            return result;
        }

        const simdUnary = [_][]const u8{
            "simd_sum", "simd_product", "simd_min", "simd_max",
            "simd_prefix_exclusive_sum", "simd_prefix_inclusive_sum",
        };
        for (simdUnary) |fn_name| {
            if (std.mem.eql(u8, name, fn_name)) {
                try self.requireArgCount(args, loc, 1, 1, name);
                const t = try self.checkExpr(args[0]);
                if (!self.isNumericTy(t) or self.tyKind(t) == .matrix) return self.fail(loc, "function '{s}' expects a numeric scalar or vector", .{name});
                return t;
            }
        }
        const simdFirstArg = [_][]const u8{
            "simd_shuffle", "simd_shuffle_xor", "simd_shuffle_up", "simd_shuffle_down",
            "simd_broadcast", "simd_shuffle_and_fill_up", "simd_shuffle_and_fill_down",
        };
        for (simdFirstArg) |fn_name| {
            if (std.mem.eql(u8, name, fn_name)) {
                try self.requireArgCount(args, loc, 2, 4, name);
                const t = try self.checkExpr(args[0]);
                if (!self.isNumericTy(t)) return self.fail(loc, "function '{s}' expects numeric arguments", .{name});
                for (args[1..]) |a| {
                    const at = try self.checkExpr(a);
                    if (!self.isIntTy(at)) return self.fail(a.getLoc(), "argument to '{s}' must be an integer", .{name});
                }
                return t;
            }
        }
        if (std.mem.eql(u8, name, "simd_any") or std.mem.eql(u8, name, "simd_all") or
            std.mem.eql(u8, name, "simd_is_first") or std.mem.eql(u8, name, "simd_is_helper_thread"))
        {
            try self.requireArgCount(args, loc, if (std.mem.eql(u8, name, "simd_any") or std.mem.eql(u8, name, "simd_all")) 1 else 0, 1, name);
            for (args) |a| _ = try self.checkExpr(a);
            return self.boolTy();
        }
        if (std.mem.eql(u8, name, "simd_active_threads_mask")) {
            try self.requireArgCount(args, loc, 0, 0, name);
            return self.u32Ty();
        }

        const intOnlyUnary = [_][]const u8{ "clz", "ctz", "popcount", "reverse_bits" };
        for (intOnlyUnary) |fn_name| {
            if (std.mem.eql(u8, name, fn_name)) {
                try self.requireArgCount(args, loc, 1, 1, name);
                const t = try self.checkExpr(args[0]);
                if (!self.isIntTy(t)) return self.fail(loc, "function '{s}' expects an integer argument", .{name});
                return t;
            }
        }
        const sameShapeUnary = [_][]const u8{
            "sin",      "cos",      "tan",      "asin",   "acos",     "atan",    "sinh",  "cosh",
            "tanh",     "sqrt",     "rsqrt",    "exp",    "exp2",     "exp10",   "log",   "log2",
            "log10",    "log1p",    "floor",    "ceil",   "round",    "trunc",   "fract", "frac",
            "sign",     "abs",      "fabs",     "saturate", "radians", "degrees", "dfdx", "dfdy",
            "fwidth",               "normalize", "cbrt",    "erf",    "erfc",     "tgamma",  "lgamma", "rint",
            "nearbyint", "lrint",   "lround", "asinh", "acosh", "atanh",
        };
        for (sameShapeUnary) |fn_name| {
            if (std.mem.eql(u8, name, fn_name)) {
                try self.requireArgCount(args, loc, 1, 1, name);
                const t = try self.checkExpr(args[0]);
                if (std.mem.eql(u8, name, "normalize")) {
                    if (self.tyKind(t) != .vector) return self.fail(loc, "normalize expects a vector argument", .{});
                    return t;
                }
                if (!self.isNumericTy(t) and !self.isBoolTy(t)) return self.fail(loc, "function '{s}' expects a numeric argument", .{name});
                return t;
            }
        }
        const floatPredicates = [_][]const u8{ "isnan", "isinf", "isfinite" };
        for (floatPredicates) |fn_name| {
            if (std.mem.eql(u8, name, fn_name)) {
                try self.requireArgCount(args, loc, 1, 1, name);
                const t = try self.checkExpr(args[0]);
                if (!self.isNumericTy(t) or self.tyKind(t) == .matrix) return self.fail(loc, "function '{s}' expects a scalar or vector argument", .{name});
                return try self.boolShape(t);
            }
        }
        const allAny = [_][]const u8{ "all", "any" };
        for (allAny) |fn_name| {
            if (std.mem.eql(u8, name, fn_name)) {
                try self.requireArgCount(args, loc, 1, 1, name);
                const t = try self.checkExpr(args[0]);
                if (!self.isBoolTy(t) and !self.isIntTy(t)) return self.fail(loc, "function '{s}' expects a bool vector argument", .{name});
                return self.boolTy();
            }
        }
        if (std.mem.eql(u8, name, "dot")) {
            try self.requireArgCount(args, loc, 2, 2, name);
            const a = try self.checkExpr(args[0]);
            const b = try self.checkExpr(args[1]);
            const at = self.arena.get(a).*;
            const bt = self.arena.get(b).*;
            if (at.kind != .vector or bt.kind != .vector or at.len != bt.len) return self.fail(loc, "dot expects two vectors of the same length", .{});
            if (!self.isNumericTy(a) or !self.isNumericTy(b)) return self.fail(loc, "dot expects numeric vectors", .{});
            return self.scalarId(commonScalar(self.elemScalar(a), self.elemScalar(b)));
        }
        if (std.mem.eql(u8, name, "cross")) {
            try self.requireArgCount(args, loc, 2, 2, name);
            const a = try self.checkExpr(args[0]);
            const b = try self.checkExpr(args[1]);
            if (self.tyKind(a) != .vector or self.vectorLenOf(a) != 3 or self.tyKind(b) != .vector or self.vectorLenOf(b) != 3) {
                return self.fail(loc, "cross expects two 3 component float vectors", .{});
            }
            if (!self.isFloatTy(a) or !self.isFloatTy(b)) return self.fail(loc, "cross expects floating point vectors", .{});
            return a;
        }
        if (std.mem.eql(u8, name, "length") or std.mem.eql(u8, name, "distance")) {
            if (std.mem.eql(u8, name, "length")) try self.requireArgCount(args, loc, 1, 1, name) else try self.requireArgCount(args, loc, 2, 2, name);
            const a = try self.checkExpr(args[0]);
            if (!self.isNumericTy(a) or self.tyKind(a) == .matrix) return self.fail(loc, "function '{s}' expects a numeric scalar or vector", .{name});
            if (args.len == 2) {
                const b = try self.checkExpr(args[1]);
                if (a != b) {
                    if (self.tyKind(a) != self.tyKind(b)) return self.fail(loc, "arguments to '{s}' must have the same type", .{name});
                }
            }
            return self.scalarId(commonScalar(self.elemScalar(a), .f32));
        }
        if (std.mem.eql(u8, name, "reflect") or std.mem.eql(u8, name, "faceforward")) {
            try self.requireArgCount(args, loc, 2, 2, name);
            const a = try self.checkExpr(args[0]);
            const b = try self.checkExpr(args[1]);
            if (self.tyKind(a) != .vector or a != b) return self.fail(loc, "function '{s}' expects two vectors of the same type", .{name});
            return a;
        }
        if (std.mem.eql(u8, name, "refract")) {
            try self.requireArgCount(args, loc, 3, 3, name);
            const a = try self.checkExpr(args[0]);
            const b = try self.checkExpr(args[1]);
            const c = try self.checkExpr(args[2]);
            if (self.tyKind(a) != .vector or a != b) return self.fail(loc, "function 'refract' expects two vectors of the same type", .{});
            if (!self.isNumericTy(c)) return self.fail(loc, "third argument to 'refract' must be numeric", .{});
            return a;
        }
        if (std.mem.eql(u8, name, "rotate")) {
            try self.requireArgCount(args, loc, 2, 2, name);
            const a = try self.checkExpr(args[0]);
            const b = try self.checkExpr(args[1]);
            if (!self.isIntTy(a) or !self.isIntTy(b)) return self.fail(loc, "rotate expects integer arguments", .{});
            return a;
        }
        if (std.mem.eql(u8, name, "ldexp")) {
            try self.requireArgCount(args, loc, 2, 2, name);
            const a = try self.checkExpr(args[0]);
            const b = try self.checkExpr(args[1]);
            if (!self.isFloatTy(a) or !self.isIntTy(b)) return self.fail(loc, "ldexp expects a float value and an integer exponent", .{});
            return a;
        }
        const sameShapeBinary = [_][]const u8{
            "pow", "fmod", "atan2", "copysign", "min", "max", "step", "hypot",
            "remainder", "nextafter", "absdiff", "addsat", "subsat", "powr", "fmin", "fmax",
        };
        for (sameShapeBinary) |fn_name| {
            if (std.mem.eql(u8, name, fn_name)) {
                try self.requireArgCount(args, loc, 2, 2, name);
                const a = try self.checkExpr(args[0]);
                const b = try self.checkExpr(args[1]);
                if (std.mem.eql(u8, name, "step")) {
                    if (!self.isNumericTy(a) and !self.isBoolTy(a)) return self.fail(loc, "step expects numeric arguments", .{});
                    return b;
                }
                if ((!self.isNumericTy(a) and !self.isBoolTy(a)) or (!self.isNumericTy(b) and !self.isBoolTy(b))) {
                    return self.fail(loc, "function '{s}' expects numeric arguments", .{name});
                }
                if (std.mem.eql(u8, name, "absdiff") or std.mem.eql(u8, name, "addsat") or std.mem.eql(u8, name, "subsat")) {
                    if (!self.isIntTy(a) or !self.isIntTy(b)) return self.fail(loc, "function '{s}' expects integer arguments", .{name});
                }
                return try self.commonNumericType(a, b, loc);
            }
        }
        const ternaryFns = [_][]const u8{ "clamp", "mix", "smoothstep", "fma" };
        for (ternaryFns) |fn_name| {
            if (std.mem.eql(u8, name, fn_name)) {
                try self.requireArgCount(args, loc, 3, 3, name);
                const a = try self.checkExpr(args[0]);
                const b = try self.checkExpr(args[1]);
                const c = try self.checkExpr(args[2]);
                if (!self.isNumericTy(a) and !self.isBoolTy(a)) return self.fail(loc, "function '{s}' expects numeric arguments", .{name});
                if (!self.isNumericTy(b) and !self.isBoolTy(b)) return self.fail(loc, "function '{s}' expects numeric arguments", .{name});
                if (!self.isNumericTy(c) and !self.isBoolTy(c)) return self.fail(loc, "function '{s}' expects numeric arguments", .{name});
                if (std.mem.eql(u8, name, "smoothstep")) return c;
                return a;
            }
        }
        if (std.mem.eql(u8, name, "select")) {
            try self.requireArgCount(args, loc, 3, 3, name);
            const a = try self.checkExpr(args[0]);
            const b = try self.checkExpr(args[1]);
            const c = try self.checkExpr(args[2]);
            _ = c;
            if (!self.canImplicitConvert(b, a)) return self.fail(loc, "select arguments must have compatible types", .{});
            return a;
        }
        if (std.mem.eql(u8, name, "modf")) {
            try self.requireArgCount(args, loc, 2, 2, name);
            const a = try self.checkExpr(args[0]);
            return a;
        }
        if (std.mem.eql(u8, name, "transpose")) {
            try self.requireArgCount(args, loc, 1, 1, name);
            const a = try self.checkExpr(args[0]);
            const at = self.arena.get(a).*;
            if (at.kind != .matrix) return self.fail(loc, "transpose expects a matrix", .{});
            const rows = self.arena.get(at.elem).len;
            const cols = at.len;
            const sc = self.elemScalar(a);
            const colVec = try self.arena.vector(self.scalarId(sc), cols);
            return try self.arena.matrix(colVec, rows);
        }
        if (std.mem.eql(u8, name, "determinant")) {
            try self.requireArgCount(args, loc, 1, 1, name);
            const a = try self.checkExpr(args[0]);
            const at = self.arena.get(a).*;
            if (at.kind != .matrix or at.len != self.arena.get(at.elem).len) return self.fail(loc, "determinant expects a square matrix", .{});
            return self.scalarId(self.elemScalar(a));
        }
        if (std.mem.eql(u8, name, "inverse")) {
            try self.requireArgCount(args, loc, 1, 1, name);
            const a = try self.checkExpr(args[0]);
            const at = self.arena.get(a).*;
            if (at.kind != .matrix or at.len != self.arena.get(at.elem).len) return self.fail(loc, "inverse expects a square matrix", .{});
            return a;
        }
        if (std.mem.eql(u8, name, "fwidth") or std.mem.eql(u8, name, "dfdx") or std.mem.eql(u8, name, "dfdy")) {
            try self.requireArgCount(args, loc, 1, 1, name);
            return try self.checkExpr(args[0]);
        }
        return null;
    }

    fn checkConstructor(self: *Sema, target: TypeId, args: []*ast.Expr, loc: diag.Loc, name: []const u8) anyerror!void {
        const tt = self.arena.get(target).*;
        switch (tt.kind) {
            .bool_, .int_, .float_ => {
                if (args.len != 1) return self.fail(loc, "constructor for '{s}' expects 1 argument", .{name});
                const at = try self.checkExpr(args[0]);
                if (self.tyKind(at) == .vector or self.tyKind(at) == .matrix or self.tyKind(at) == .struct_ or self.tyKind(at) == .array or self.tyKind(at) == .texture or self.tyKind(at) == .sampler) {
                    return self.fail(loc, "cannot construct '{s}' from '{s}'", .{ name, self.typeName(at) });
                }
                return;
            },
            .vector => {
                const len = tt.len;
                if (args.len == 1) {
                    const at = try self.checkExpr(args[0]);
                    const ak = self.tyKind(at);
                    if (ak == .vector) {
                        if (self.vectorLenOf(at) != len) return self.fail(loc, "cannot construct '{s}' from vector of length {d}", .{ name, self.vectorLenOf(at) });
                        if (!self.isNumericTy(at) and !self.isBoolTy(at)) return self.fail(loc, "vector constructor needs numeric components", .{});
                        return;
                    }
                    if (self.isNumericTy(at) or self.isBoolTy(at)) {
                        if (ak == .matrix or ak == .atomic) return self.fail(loc, "cannot construct '{s}' from '{s}'", .{ name, self.typeName(at) });
                        return;
                    }
                    return self.fail(loc, "cannot construct '{s}' from '{s}'", .{ name, self.typeName(at) });
                }
                var comps: u32 = 0;
                for (args) |a| {
                    const at = try self.checkExpr(a);
                    if (!self.isNumericTy(at) and !self.isBoolTy(at)) return self.fail(a.getLoc(), "vector constructor components must be numeric", .{});
                    if (self.tyKind(at) == .matrix or self.tyKind(at) == .atomic) return self.fail(a.getLoc(), "invalid vector constructor component", .{});
                    comps += if (self.tyKind(at) == .vector) self.vectorLenOf(at) else 1;
                }
                if (comps != len) return self.fail(loc, "constructor for '{s}' needs {d} components, found {d}", .{ name, len, comps });
                return;
            },
            .matrix => {
                const cols = tt.len;
                const rows = self.arena.get(tt.elem).len;
                if (args.len == 1) {
                    const at = try self.checkExpr(args[0]);
                    if (!self.isNumericTy(at) and !self.isBoolTy(at)) return self.fail(loc, "matrix constructor expects numeric values", .{});
                    if (self.tyKind(at) == .matrix) {
                        if (at != target) return self.fail(loc, "cannot construct '{s}' from a matrix of different dimensions", .{name});
                        return;
                    }
                    return;
                }
                var colsSeen: u32 = 0;
                var comps: u32 = 0;
                for (args) |a| {
                    const at = try self.checkExpr(a);
                    if (!self.isNumericTy(at) and !self.isBoolTy(at)) return self.fail(a.getLoc(), "matrix constructor components must be numeric", .{});
                    const ak = self.tyKind(at);
                    if (ak == .vector) {
                        if (self.vectorLenOf(at) == rows and args.len == cols) {
                            colsSeen += 1;
                        } else if (self.vectorLenOf(at) == rows) {
                            comps += self.vectorLenOf(at);
                        } else {
                            comps += self.vectorLenOf(at);
                        }
                    } else if (ak == .int_ or ak == .float_ or ak == .bool_) {
                        comps += 1;
                    } else {
                        return self.fail(a.getLoc(), "invalid matrix constructor component", .{});
                    }
                }
                if (colsSeen == cols) return;
                if (comps != cols * rows) return self.fail(loc, "constructor for '{s}' needs {d} components, found {d}", .{ name, cols * rows, comps });
                return;
            },
            .struct_ => {
                if (args.len != tt.fields.len) return self.fail(loc, "constructor for struct '{s}' expects {d} arguments, found {d}", .{ tt.name, tt.fields.len, args.len });
                for (args, tt.fields) |a, f| {
                    try self.checkInitializer(a, f.ty);
                }
                return;
            },
            else => return self.fail(loc, "type '{s}' has no constructor", .{name}),
        }
    }

    fn lookupCtorType(self: *Sema, name: []const u8) !?TypeId {
        if (types.builtinScalar(name)) |s| return self.scalarId(s);
        if (types.parseVecName(name)) |vn| {
            if (vn.scalar == .none) return null;
            return try self.arena.vector(self.scalarId(vn.scalar), vn.len);
        }
        if (types.parseMatName(name)) |mn| {
            const colVec = try self.arena.vector(self.scalarId(mn.scalar), mn.rows);
            return try self.arena.matrix(colVec, mn.cols);
        }
        if (self.structIds.get(name)) |sid| {
            try self.ensureStruct(name);
            return sid;
        }
        if (self.aliasDecls.contains(name)) return try self.resolveAlias(name);
        if (self.enumTypes.get(name)) |eid| return eid;
        return null;
    }

    fn checkMemberCall(self: *Sema, baseExpr: *const ast.Expr, method: []const u8, args: []*ast.Expr, loc: diag.Loc) anyerror!TypeId {
        const baseTy = try self.checkExpr(baseExpr);
        const bt = self.arena.get(baseTy).*;
        if (bt.kind != .texture) {
            return self.fail(loc, "method '{s}' cannot be called on type '{s}'", .{ method, self.typeName(baseTy) });
        }
        const texVec = try self.textureColorType(&bt);
        if (std.mem.eql(u8, method, "sample") or std.mem.eql(u8, method, "sample_bias") or std.mem.eql(u8, method, "sample_level") or
            std.mem.eql(u8, method, "sample_compare") or std.mem.eql(u8, method, "sample_grad") or
            std.mem.eql(u8, method, "gather") or std.mem.eql(u8, method, "gather_compare"))
        {
            if (bt.texAccess != .sample) {
                return self.fail(loc, "texture method '{s}' requires access::sample", .{method});
            }
            const minArgs: usize = if (std.mem.eql(u8, method, "sample_grad")) 4 else if (std.mem.eql(u8, method, "sample_compare") or std.mem.eql(u8, method, "gather_compare")) 3 else 2;
            const maxArgs: usize = if (std.mem.eql(u8, method, "sample")) 4 else if (std.mem.eql(u8, method, "sample_bias") or std.mem.eql(u8, method, "sample_level")) 3 else if (std.mem.eql(u8, method, "sample_compare") or std.mem.eql(u8, method, "sample_grad")) 4 else if (std.mem.eql(u8, method, "gather")) 5 else 6;
            if (args.len < minArgs or args.len > maxArgs) {
                return self.fail(loc, "texture method '{s}' expects between {d} and {d} arguments, found {d}", .{ method, minArgs, maxArgs, args.len });
            }
            const at = try self.checkExpr(args[0]);
            if (self.tyKind(at) != .sampler) return self.fail(args[0].getLoc(), "first argument to '{s}' must be a sampler", .{method});
            for (args[1..]) |a| _ = try self.checkExpr(a);
            if (std.mem.eql(u8, method, "sample_compare")) {
                const sc: Scalar = switch (bt.texSample) {
                    .f32 => .f32,
                    .f16 => .f16,
                    .i32 => .i32,
                    .u32 => .u32,
                };
                return self.scalarId(sc);
            }
            return texVec;
        }
        if (std.mem.eql(u8, method, "read")) {
            if (bt.texAccess == .write) return self.fail(loc, "texture method 'read' cannot be used with access::write", .{});
            if (args.len < 1 or args.len > 3) return self.fail(loc, "texture method 'read' expects between 1 and 3 arguments, found {d}", .{args.len});
            for (args) |a| _ = try self.checkExpr(a);
            return texVec;
        }
        if (std.mem.eql(u8, method, "write")) {
            if (bt.texAccess == .read or bt.texAccess == .sample) return self.fail(loc, "texture method 'write' requires access::write or access::read_write", .{});
            if (args.len < 2 or args.len > 4) return self.fail(loc, "texture method 'write' expects between 2 and 4 arguments, found {d}", .{args.len});
            for (args) |a| _ = try self.checkExpr(a);
            return self.arena.voidTy();
        }
        const infoMethods = [_][]const u8{ "get_width", "get_height", "get_depth", "get_num_mip_levels", "get_array_size" };
        for (infoMethods) |im| {
            if (std.mem.eql(u8, method, im)) {
                try self.requireArgCount(args, loc, 0, 0, method);
                return self.u32Ty();
            }
        }
        if (std.mem.eql(u8, method, "fence")) {
            try self.requireArgCount(args, loc, 0, 0, method);
            return self.arena.voidTy();
        }
        return self.fail(loc, "texture type has no method named '{s}'", .{method});
    }

    fn textureColorType(self: *Sema, bt: *const types.Type) !TypeId {
        const sc: Scalar = switch (bt.texSample) {
            .f32 => .f32,
            .f16 => .f16,
            .i32 => .i32,
            .u32 => .u32,
        };
        if (bt.texDim == .d1) return self.scalarId(sc);
        return try self.arena.vector(self.scalarId(sc), 4);
    }

    fn checkCall(self: *Sema, e: *const ast.Expr) anyerror!TypeId {
        const c = e.call;
        // member calls
        if (c.callee.* == .member) {
            const m = c.callee.member;
            return self.checkMemberCall(m.base, m.name, c.args, c.loc);
        }
        if (c.callee.* != .ident) {
            return self.fail(c.loc, "called object is not a function", .{});
        }
        const rawName = c.callee.ident.name;
        const name = stripNamespace(rawName);

        // constructor?
        if (std.mem.eql(u8, name, "sampler")) {
            for (c.args) |a| _ = try self.checkExpr(a);
            return self.arena.sampler();
        }
        if (try self.lookupCtorType(name)) |ctorTy| {
            try self.checkConstructor(ctorTy, c.args, c.loc, name);
            return ctorTy;
        }

        // user functions first
        if (self.funcByName.get(name)) |cands| {
            var best: ?usize = null;
            var bestScore: u32 = 0;
            var tie = false;
            for (cands.items) |fi| {
                const f = self.funcs.items[fi];
                if (f.params.len != c.args.len) continue;
                var score: u32 = 1;
                var ok = true;
                for (f.params, c.args) |p, a| {
                    const at = try self.checkExpr(a);
                    if (p.isRef) {
                        if (!self.isLValue(a)) {
                            ok = false;
                            break;
                        }
                        if (!p.refConst and self.isConstLValue(a)) {
                            ok = false;
                            break;
                        }
                    }
                    if (at == p.callTy) {
                        score += 2;
                    } else if (self.canImplicitConvert(at, p.callTy)) {
                        score += 1;
                    } else {
                        ok = false;
                        break;
                    }
                }
                if (!ok) continue;
                if (best == null or score > bestScore) {
                    best = fi;
                    bestScore = score;
                    tie = false;
                } else if (score == bestScore) {
                    tie = true;
                }
            }
            if (best) |fi| {
                if (tie) return self.fail(c.loc, "ambiguous call to overloaded function '{s}'", .{name});
                return self.funcs.items[fi].ret;
            }
            // overload set exists but no match: build a diagnostic
            return self.fail(c.loc, "no matching overload for function '{s}' with {d} arguments", .{ name, c.args.len });
        }

        if (try self.checkBuiltinCall(name, c.args, c.loc)) |ty| return ty;

        return self.fail(c.loc, "call to undeclared function '{s}'", .{name});
    }

    fn checkExpr(self: *Sema, e: *const ast.Expr) anyerror!TypeId {
        switch (e.*) {
            .intLit => |lit| return parseIntLitType(self, lit.text, lit.loc),
            .floatLit => |lit| {
                const last = lit.text[lit.text.len - 1];
                if (last == 'h' or last == 'H') return self.scalarId(.f16);
                return self.f32Ty();
            },
            .boolLit => return self.boolTy(),
            .charLit => return self.scalarId(.i8),
            .stringLit => |lit| return self.fail(lit.loc, "string literals are not supported in shader code", .{}),
            .ident => |id| return self.resolveIdent(id.name, id.loc),
            .unary => return self.checkUnary(e),
            .binary => return self.checkBinary(e),
            .assign => return self.checkAssign(e),
            .ternary => return self.checkTernary(e),
            .cast => return self.checkCast(e),
            .sizeofType => |st| {
                const id = try self.resolveTypeBase(&st.ty);
                if (self.tyKind(id) == .void_) return self.fail(st.loc, "sizeof(void) is not valid", .{});
                return self.u32Ty();
            },
            .call => return self.checkCall(e),
            .member => |m| {
                const bt = try self.checkExpr(m.base);
                return self.memberType(bt, m.name, m.loc);
            },
            .index => |ix| {
                const bt = try self.checkExpr(ix.base);
                const it = try self.checkExpr(ix.idx);
                if (!self.isIntTy(it) and !self.isBoolTy(it)) return self.fail(ix.idx.getLoc(), "index must have an integer type", .{});
                const res = try self.indexResultType(bt, ix.loc);
                return res;
            },
            .initList => |il| return self.fail(il.loc, "initializer list is not valid in this context", .{}),
        }
    }

    // ---------- statements ----------

    fn checkVarDecl(self: *Sema, v: *const ast.VarDecl) anyerror!void {
        var ty: TypeId = undefined;
        if (std.mem.eql(u8, v.ty.base, "auto")) {
            if (v.ty.ptrDepth != 0 or v.ty.isRef or v.arrayDims.len != 0) {
                return self.fail(v.loc, "'auto' cannot be used with pointers, references or array dimensions", .{});
            }
            const initExpr = v.init orelse return self.fail(v.loc, "'auto' variable '{s}' needs an initializer", .{v.name});
            if (initExpr.* == .initList) return self.fail(v.loc, "'auto' variable '{s}' cannot use an initializer list", .{v.name});
            ty = try self.checkExpr(initExpr);
            if (self.tyKind(ty) == .void_) return self.fail(v.loc, "variable '{s}' cannot have type void", .{v.name});
        } else {
            ty = try self.resolveTypeWithDims(&v.ty, v.arrayDims);
            if (self.tyKind(ty) == .void_) return self.fail(v.loc, "variable '{s}' cannot have type void", .{v.name});
            if (v.init) |initExpr| {
                try self.checkInitializer(initExpr, ty);
            } else if (v.quals.isConst and !v.quals.isConstexpr) {
                return self.fail(v.loc, "const variable '{s}' requires an initializer", .{v.name});
            }
        }
        try self.declareVar(v.name, .{ .ty = ty, .isConst = v.quals.isConst, .loc = v.loc }, v.loc);
    }

    fn checkStmt(self: *Sema, s: *const ast.Stmt) anyerror!void {
        switch (s.*) {
            .block => |b| {
                try self.pushScope();
                defer self.popScope();
                for (b.stmts) |st| try self.checkStmt(st);
            },
            .varDecl => |decls| {
                for (decls) |v| try self.checkVarDecl(v);
            },
            .expr => |ex| {
                _ = try self.checkExpr(ex.e);
            },
            .ifStmt => |i| {
                try self.checkCondition(i.cond, "if condition");
                try self.checkStmt(i.then);
                if (i.else_) |el| try self.checkStmt(el);
            },
            .whileStmt => |w| {
                try self.checkCondition(w.cond, "while condition");
                self.loopDepth += 1;
                defer self.loopDepth -= 1;
                try self.checkStmt(w.body);
            },
            .doWhileStmt => |w| {
                self.loopDepth += 1;
                defer self.loopDepth -= 1;
                try self.checkStmt(w.body);
                try self.checkCondition(w.cond, "do while condition");
            },
            .forStmt => |f| {
                try self.pushScope();
                defer self.popScope();
                if (f.init) |ini| try self.checkStmt(ini);
                if (f.cond) |c| try self.checkCondition(c, "for condition");
                if (f.step) |st| _ = try self.checkExpr(st);
                self.loopDepth += 1;
                defer self.loopDepth -= 1;
                try self.checkStmt(f.body);
            },
            .switchStmt => |sw| {
                const ct = try self.checkExpr(sw.cond);
                if (!self.isIntTy(ct) and !self.isBoolTy(ct)) return self.fail(sw.cond.getLoc(), "switch condition must have an integer type", .{});
                self.switchDepth += 1;
                defer self.switchDepth -= 1;
                try self.checkStmt(sw.body);
            },
            .caseStmt => |cs| {
                if (self.switchDepth == 0) return self.fail(cs.loc, "'case' or 'default' outside of a switch statement", .{});
                if (cs.value) |v| {
                    const vt = try self.checkExpr(v);
                    if (!self.isIntTy(vt) and !self.isBoolTy(vt)) return self.fail(v.getLoc(), "case value must have an integer type", .{});
                    _ = try self.evalConst(v);
                }
            },
            .returnStmt => |r| {
                const retTy = self.currentRet orelse return self.fail(r.loc, "'return' outside of a function", .{});
                const isVoid = self.tyKind(retTy) == .void_;
                if (r.value) |v| {
                    if (isVoid) return self.fail(r.loc, "void function '{s}' cannot return a value", .{self.currentName});
                    try self.checkInitializer(v, retTy);
                } else if (!isVoid) {
                    return self.fail(r.loc, "function '{s}' must return a value of type '{s}'", .{ self.currentName, self.typeName(retTy) });
                }
            },
            .breakStmt => |b| {
                if (self.loopDepth == 0 and self.switchDepth == 0) return self.fail(b.loc, "'break' outside of a loop or switch", .{});
            },
            .continueStmt => |c| {
                if (self.loopDepth == 0) return self.fail(c.loc, "'continue' outside of a loop", .{});
            },
            .staticAssert => |sa| {
                const v = try self.evalConst(sa.cond);
                if (v == 0) return self.fail(sa.loc, "static_assert failed: {s}", .{sa.msg});
            },
            .empty => {},
        }
    }

    // ---------- entry point validation ----------

    fn hasBindingAttr(attrs: []const types.AttrVal) bool {
        for (attrs) |a| {
            switch (a.kind) {
                .buffer, .texture, .sampler, .attribute, .stage_in, .user => return true,
                else => if (a.isBuiltinStageIn()) return true,
            }
        }
        return false;
    }

    fn indexInList(list: []const u32, idx: u32) bool {
        for (list) |x| if (x == idx) return true;
        return false;
    }

    fn builtinAllowedInStage(kind: types.AttrKind, stage: types.Stage) bool {
        return switch (kind) {
            .vertex_id, .instance_id, .vertex_index, .instance_index => stage == .vertex,
            .front_facing, .sample_id, .position, .point_size => stage == .fragment,
            .thread_position_in_grid, .threadgroup_position_in_grid, .thread_position_in_threadgroup,
            .threads_per_threadgroup, .threadgroups_per_grid, .thread_index_in_threadgroup,
            .thread_index_in_simdgroup, .threads_per_simdgroup, .simdgroup_index_in_threadgroup,
            .max_total_threads_per_threadgroup => stage == .kernel,
            else => true,
        };
    }

    fn validateStageInStruct(self: *Sema, ty: TypeId, decl: *const ast.StructDecl, stage: types.Stage, loc: diag.Loc) anyerror!void {
        _ = loc;
        const t = self.arena.get(ty).*;
        if (t.kind != .struct_) return self.fail(decl.loc, "stage_in parameter must have a struct type", .{});
        if (decl.fields.len != t.fields.len) return self.fail(decl.loc, "stage_in struct fields are not resolved", .{});
        var attrIndices: std.ArrayList(u32) = .empty;
        for (decl.fields) |f| {
            // Vertex input structs must bind every member. Fragment input structs
            // may carry plain interpolated values, but a member never needs more
            // than one binding attribute.
            if (stage == .vertex and !hasBindingAttr(f.attrs)) {
                return self.fail(f.loc, "vertex stage_in field '{s}' needs an attribute such as [[attribute(0)]]", .{f.name});
            }
            var bindingCount: u32 = 0;
            for (f.attrs) |a| {
                switch (a.kind) {
                    .attribute => {
                        bindingCount += 1;
                        if (indexInList(attrIndices.items, a.idx)) return self.fail(f.loc, "duplicate vertex attribute index {d} in stage_in struct", .{a.idx});
                        try attrIndices.append(self.alloc, a.idx);
                    },
                    .user, .color, .depth, .flat => bindingCount += 1,
                    .position, .point_size, .front_facing, .sample_id => {
                        if (!builtinAllowedInStage(a.kind, stage)) {
                            return self.fail(f.loc, "attribute [[{s}]] is not valid in a {s} stage_in struct", .{ @tagName(a.kind), @tagName(stage) });
                        }
                        bindingCount += 1;
                    },
                    else => {
                        if (a.isBuiltinStageIn()) {
                            if (!builtinAllowedInStage(a.kind, stage)) {
                                return self.fail(f.loc, "attribute [[{s}]] is not valid in a {s} stage_in struct", .{ @tagName(a.kind), @tagName(stage) });
                            }
                            bindingCount += 1;
                        }
                    },
                }
            }
            if (bindingCount > 1) return self.fail(f.loc, "stage_in field '{s}' has more than one binding attribute", .{f.name});
        }
    }

    fn validateEntryPoint(self: *Sema, f: *const FuncInfo) anyerror!void {
        const decl = f.decl;
        if (f.stage == .none) return;
        if (decl.body == null) return self.fail(decl.loc, "entry point '{s}' must have a body", .{decl.name});
        if (f.stage == .kernel) {
            if (self.tyKind(f.ret) != .void_) return self.fail(decl.loc, "kernel function '{s}' must return void", .{decl.name});
        } else {
            if (self.tyKind(f.ret) == .void_) return self.fail(decl.loc, "{s} function '{s}' must return a value", .{ @tagName(f.stage), decl.name });
        }
        if (self.tyKind(f.ret) == .struct_) {
            const rt = self.arena.get(f.ret).*;
            var hasRequired = false;
            for (rt.fields) |fld| {
                for (fld.attrs) |a| {
                    if (f.stage == .vertex and a.kind == .position) hasRequired = true;
                    if (f.stage == .fragment and (a.kind == .color or a.kind == .depth)) hasRequired = true;
                }
            }
            if (!hasRequired) {
                return self.fail(decl.loc, "{s} function '{s}' returns struct '{s}' without a {s} member attribute", .{
                    @tagName(f.stage), decl.name, rt.name, if (f.stage == .vertex) "[[position]]" else "[[color(n)]] or [[depth(n)]]",
                });
            }
        }

        var buffers: std.ArrayList(u32) = .empty;
        var textures: std.ArrayList(u32) = .empty;
        var samplers: std.ArrayList(u32) = .empty;
        var attributes: std.ArrayList(u32) = .empty;

        for (decl.params, f.params) |param, pi| {
            const pname = param.name orelse "<unnamed>";
            var bindingCount: u32 = 0;
            for (param.attrs) |a| {
                switch (a.kind) {
                    .buffer => {
                        bindingCount += 1;
                        if (indexInList(buffers.items, a.idx)) return self.fail(param.loc, "duplicate buffer index {d}", .{a.idx});
                        try buffers.append(self.alloc, a.idx);
                        if (self.tyKind(pi.ty) != .pointer) {
                            return self.fail(param.loc, "buffer parameter '{s}' must be a pointer or reference", .{pname});
                        }
                    },
                    .texture => {
                        bindingCount += 1;
                        if (indexInList(textures.items, a.idx)) return self.fail(param.loc, "duplicate texture index {d}", .{a.idx});
                        try textures.append(self.alloc, a.idx);
                        if (self.tyKind(pi.ty) != .texture) {
                            return self.fail(param.loc, "texture parameter '{s}' must have a texture type", .{pname});
                        }
                    },
                    .sampler => {
                        bindingCount += 1;
                        if (indexInList(samplers.items, a.idx)) return self.fail(param.loc, "duplicate sampler index {d}", .{a.idx});
                        try samplers.append(self.alloc, a.idx);
                        if (self.tyKind(pi.ty) != .sampler) {
                            return self.fail(param.loc, "sampler parameter '{s}' must have type sampler", .{pname});
                        }
                    },
                    .attribute => {
                        bindingCount += 1;
                        if (f.stage == .kernel) return self.fail(param.loc, "kernel parameters cannot use [[attribute({d})]]", .{a.idx});
                        if (indexInList(attributes.items, a.idx)) return self.fail(param.loc, "duplicate attribute index {d}", .{a.idx});
                        try attributes.append(self.alloc, a.idx);
                    },
                    .stage_in => {
                        bindingCount += 1;
                        if (f.stage == .kernel) return self.fail(param.loc, "kernel parameters cannot use [[stage_in]]", .{});
                        if (self.tyKind(pi.ty) != .struct_) return self.fail(param.loc, "stage_in parameter '{s}' must have a struct type", .{pname});
                        // find the struct declaration to validate field attributes
                        const st = self.arena.get(pi.ty).*;
                        if (self.structDecls.get(st.name)) |sd| {
                            try self.validateStageInStruct(pi.ty, sd, f.stage, param.loc);
                        }
                    },
                    .user => bindingCount += 1,
                    else => {
                        if (a.isBuiltinStageIn()) {
                            if (!builtinAllowedInStage(a.kind, f.stage)) {
                                return self.fail(param.loc, "attribute [[{s}]] is not valid in a {s} function", .{ @tagName(a.kind), @tagName(f.stage) });
                            }
                            bindingCount += 1;
                        }
                    },
                }
            }
            if (bindingCount == 0) {
                return self.fail(param.loc, "entry point parameter '{s}' needs a binding attribute such as [[buffer(0)]] or [[stage_in]]", .{pname});
            }
            if (bindingCount > 1) {
                return self.fail(param.loc, "entry point parameter '{s}' has more than one binding attribute", .{pname});
            }
        }
    }

    // ---------- top level passes ----------

    fn collectTypes(self: *Sema) !void {
        for (self.unit.decls) |*d| {
            switch (d.*) {
                .struct_ => |*sd| {
                    if (self.structIds.contains(sd.name)) return self.fail(sd.loc, "redefinition of struct '{s}'", .{sd.name});
                    const id = try self.arena.newStructShell(sd.name);
                    try self.structDecls.put(sd.name, sd);
                    try self.structIds.put(sd.name, id);
                    try self.structState.put(sd.name, 0);
                },
                .alias => |*ad| {
                    if (self.aliasDecls.contains(ad.name)) return self.fail(ad.loc, "redefinition of type alias '{s}'", .{ad.name});
                    try self.aliasDecls.put(ad.name, ad);
                },
                else => {},
            }
        }
        // enums and enum constants
        for (self.unit.decls) |*d| {
            switch (d.*) {
                .enum_ => |ed| {
                    if (self.enumTypes.contains(ed.name)) return self.fail(ed.loc, "redefinition of enum '{s}'", .{ed.name});
                    var enumTy = self.i32Ty();
                    if (ed.underlying) |*ut| {
                        const resolved = try self.resolveTypeBase(ut);
                        if (!self.isIntTy(resolved) or self.tyKind(resolved) != .int_) {
                            return self.fail(ed.loc, "enum '{s}' underlying type must be an integer type", .{ed.name});
                        }
                        enumTy = resolved;
                    }
                    try self.enumTypes.put(ed.name, enumTy);
                    var next: i64 = 0;
                    for (ed.members) |m| {
                        if (self.constInts.contains(m.name)) return self.fail(m.loc, "redefinition of enumerator '{s}'", .{m.name});
                        if (m.value) |v| {
                            next = try self.evalConst(v);
                        }
                        try self.constInts.put(m.name, next);
                        const fullName = try std.fmt.allocPrint(self.alloc, "{s}::{s}", .{ ed.name, m.name });
                        try self.constInts.put(fullName, next);
                        try self.enumMembers.put(fullName, enumTy);
                        try self.enumMembers.put(m.name, enumTy);
                        next += 1;
                    }
                },
                else => {},
            }
        }
        // program scope integer constants used in array sizes and template arguments
        for (self.unit.decls) |*d| {
            switch (d.*) {
                .global => |gv| {
                    if ((gv.quals.isConst or gv.quals.isConstexpr) and gv.init != null) {
                        if (types.builtinScalar(gv.ty.base)) |s| {
                            if (s.isInt() and gv.ty.ptrDepth == 0 and !gv.ty.isRef and gv.arrayDims.len == 0) {
                                if (self.tryConstInt(gv.init.?)) |v| {
                                    try self.constInts.put(gv.name, v);
                                }
                            }
                        }
                    }
                },
                else => {},
            }
        }
    }

    fn resolveAllStructs(self: *Sema) !void {
        var it = self.structIds.iterator();
        while (it.next()) |entry| {
            try self.ensureStruct(entry.key_ptr.*);
        }
    }

    fn funcPtr(d: *const ast.TopDecl) ?*const ast.FunctionDecl {
        return switch (d.*) {
            .func => &d.func,
            else => null,
        };
    }

    fn globalVarPtr(d: *const ast.TopDecl) ?*const ast.VarDecl {
        return switch (d.*) {
            .global => &d.global,
            else => null,
        };
    }

    fn collectFunctions(self: *Sema) anyerror!void {
        for (self.unit.decls) |*d| {
            const fp = funcPtr(d) orelse continue;
            const ret = try self.resolveTypeBase(&fp.retTy);
            var params: std.ArrayList(ParamInfo) = .empty;
            for (fp.params) |p| {
                const pty = try self.resolveTypeWithDims(&p.ty, p.arrayDims);
                if (self.tyKind(pty) == .void_) return self.fail(p.loc, "parameter cannot have type void", .{});
                var callTy = pty;
                var isRef = false;
                var refConst = false;
                if (p.ty.isRef) {
                    isRef = true;
                    const pt = self.arena.get(pty).*;
                    if (pt.kind == .pointer) {
                        callTy = pt.elem;
                        refConst = p.quals.isConst or pt.space == .uniform;
                    }
                }
                try params.append(self.alloc, .{ .ty = pty, .callTy = callTy, .isRef = isRef, .refConst = refConst, .name = p.name });
            }
            const owned = try params.toOwnedSlice(self.alloc);
            // check for duplicate signature
            if (self.funcByName.get(fp.name)) |cands| {
                for (cands.items) |fi| {
                    const other = self.funcs.items[fi];
                    if (other.params.len != owned.len) continue;
                    var same = true;
                    for (other.params, owned) |a, b| {
                        if (a.ty != b.ty) {
                            same = false;
                            break;
                        }
                    }
                    if (same) return self.fail(fp.loc, "redefinition of function '{s}' with the same parameter types", .{fp.name});
                }
            }
            const idx = self.funcs.items.len;
            try self.funcs.append(self.alloc, .{
                .decl = fp,
                .ret = ret,
                .params = owned,
                .stage = fp.stage,
            });
            const gop = try self.funcByName.getOrPut(fp.name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.alloc, idx);
        }
    }

    fn collectGlobals(self: *Sema) anyerror!void {
        for (self.unit.decls) |*d| {
            const gv = globalVarPtr(d) orelse continue;
            const ty = try self.resolveTypeWithDims(&gv.ty, gv.arrayDims);
            if (self.tyKind(ty) == .void_) return self.fail(gv.loc, "global variable '{s}' cannot have type void", .{gv.name});
            if (self.globals.contains(gv.name)) return self.fail(gv.loc, "redefinition of global variable '{s}'", .{gv.name});
            try self.globals.put(gv.name, .{ .ty = ty, .isConst = gv.quals.isConst, .loc = gv.loc });
        }
        for (self.unit.decls) |*d| {
            const gv = globalVarPtr(d) orelse continue;
            if (gv.init) |initExpr| {
                const info = self.globals.get(gv.name).?;
                try self.checkInitializer(initExpr, info.ty);
            } else if (gv.quals.isConst and !gv.quals.isConstexpr) {
                return self.fail(gv.loc, "const variable '{s}' requires an initializer", .{gv.name});
            }
        }
    }

    fn checkFunctionBody(self: *Sema, f: *const FuncInfo) anyerror!void {
        const decl = f.decl;
        try self.validateEntryPoint(f);
        const body = decl.body orelse return;
        self.scopes.items.len = 0;
        try self.pushScope();
        defer self.popScope();
        for (decl.params, f.params) |p, pi| {
            if (p.name) |pn| {
                var isConst = p.quals.isConst or (pi.isRef and pi.refConst);
                // The constant address space is read only.
                const declaredTy = self.arena.get(pi.ty).*;
                if (declaredTy.kind == .pointer and declaredTy.space == .uniform) isConst = true;
                try self.declareVar(pn, .{ .ty = pi.callTy, .isConst = isConst, .loc = p.loc }, p.loc);
            }
        }
        self.currentRet = f.ret;
        self.currentStage = f.stage;
        self.currentName = decl.name;
        self.loopDepth = 0;
        self.switchDepth = 0;
        try self.checkStmt(body);
        self.currentRet = null;
        self.currentStage = .none;
        self.currentName = "";
    }

    fn checkStaticAsserts(self: *Sema) !void {
        for (self.unit.decls) |*d| {
            switch (d.*) {
                .static_assert => |sa| {
                    const v = try self.evalConst(sa.cond);
                    if (v == 0) return self.fail(sa.loc, "static_assert failed: {s}", .{sa.msg});
                },
                else => {},
            }
        }
    }

    fn run(self: *Sema) !void {
        try self.collectTypes();
        try self.resolveAllStructs();
        try self.checkStaticAsserts();
        try self.collectFunctions();
        try self.collectGlobals();
        for (self.funcs.items) |*f| {
            try self.checkFunctionBody(f);
        }
    }
};

fn scalarConv(from: Scalar, to: Scalar) bool {
    if (from == to) return true;
    if (from == .none or to == .none) return false;
    return true;
}

fn parseIntLit(text: []const u8) !i64 {
    var digits = text;
    var base: u8 = 10;
    if (digits.len > 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
        base = 16;
        digits = digits[2..];
    } else if (digits.len > 2 and digits[0] == '0' and (digits[1] == 'b' or digits[1] == 'B')) {
        base = 2;
        digits = digits[2..];
    }
    var end = digits.len;
    while (end > 0) {
        const c = digits[end - 1];
        if (c == 'u' or c == 'U' or c == 'l' or c == 'L') end -= 1 else break;
    }
    if (end == 0) return error.InvalidInt;
    return std.fmt.parseInt(i64, digits[0..end], base) catch |err| switch (err) {
        error.Overflow => return error.InvalidInt,
        else => return error.InvalidInt,
    };
}

fn parseIntLitType(self: *Sema, text: []const u8, loc: diag.Loc) anyerror!TypeId {
    var digits = text;
    var base: u8 = 10;
    if (digits.len > 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
        base = 16;
        digits = digits[2..];
    } else if (digits.len > 2 and digits[0] == '0' and (digits[1] == 'b' or digits[1] == 'B')) {
        base = 2;
        digits = digits[2..];
    }
    var unsigned = false;
    var isLong = false;
    var end = digits.len;
    while (end > 0) {
        const c = digits[end - 1];
        if (c == 'u' or c == 'U') {
            unsigned = true;
            end -= 1;
        } else if (c == 'l' or c == 'L') {
            isLong = true;
            end -= 1;
        } else break;
    }
    if (end == 0) return self.fail(loc, "invalid integer literal '{s}'", .{text});
    const value = std.fmt.parseInt(u64, digits[0..end], base) catch {
        return self.fail(loc, "integer literal '{s}' is out of range", .{text});
    };
    if (isLong) {
        if (unsigned) return self.scalarId(.u64);
        if (value > 0x7fffffffffffffff) return self.scalarId(.u64);
        return self.scalarId(.i64);
    }
    if (unsigned) {
        if (value <= 0xffffffff) return self.u32Ty();
        return self.scalarId(.u64);
    }
    if (value <= 0x7fffffff) return self.i32Ty();
    if (value <= 0xffffffff) return self.u32Ty();
    if (value <= 0x7fffffffffffffff) return self.scalarId(.i64);
    return self.scalarId(.u64);
}

fn charValue(text: []const u8) i64 {
    if (text.len < 3) return 0;
    if (text[1] == '\\' and text.len >= 4) {
        return switch (text[2]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            '0' => 0,
            '\\' => '\\',
            '\'' => '\'',
            else => text[2],
        };
    }
    return text[1];
}

// Runs semantic analysis on a parsed unit and reports all errors through rep.
// The returned type arena is owned by the caller's allocator and can be used
// for reflection over struct layouts.
pub fn analyze(alloc: std.mem.Allocator, unit: *const ast.Unit, rep: *diag.Reporter) !types.TypeArena {
    var sema = try Sema.init(alloc, unit, rep);
    sema.run() catch |err| switch (err) {
        error.CompileError => return err,
        else => return err,
    };
    return sema.arena;
}
