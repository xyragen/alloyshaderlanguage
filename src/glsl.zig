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
const ast = @import("ast.zig");
const types = @import("types.zig");
const diag = @import("diag.zig");

const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

// Options for lowering a checked translation unit to Vulkan GLSL 450.
pub const Options = struct {
    entry: ?[]const u8 = null,
    local_size: ?[3]u32 = null,
    check_only: bool = false,
};

const TexDim = enum { d1, d2, d3, cube, d2Array, cubeArray };
const TexAccess = enum { sample, read, write, readWrite };
const TexSample = enum { f32, f16, i32, u32 };

const TexInfo = struct {
    dim: TexDim = .d2,
    access: TexAccess = .sample,
    sample: TexSample = .f32,
    isDepth: bool = false,

    fn isImage(self: TexInfo) bool {
        return self.access == .write or self.access == .readWrite;
    }
};

const RType = struct {
    gtype: []const u8 = "void",
    rank: u32 = 0,
    ptr: u32 = 0,
    isRef: bool = false,
    isConst: bool = false,
    space: ?types.AddrSpace = null,
    tex: ?TexInfo = null,
    isSampler: bool = false,
    isAtomic: bool = false,
    structName: ?[]const u8 = null,
    isVoid: bool = false,
};

const SymKind = enum { value, buffer_array, buffer_ref, texture, sampler };

const Sym = struct {
    kind: SymKind = .value,
    gtype: ?[]const u8 = null,
    rank: u32 = 0,
    tex: ?TexInfo = null,
    buf_name: ?[]const u8 = null,
    buf_base: ?[]const u8 = null,
};

const PtrCtxEntry = struct { buf: []const u8, base: ?[]const u8 };
const PtrArg = struct { buf: []const u8, base_text: []const u8 };
const PtrHelperSpec = struct {
    func: *const ast.FunctionDecl,
    name: []const u8,
    buffers: []const []const u8,
};
const PtrCallSpec = struct {
    spec_index: usize,
    bases: []const []const u8,
};

const ExprInfo = struct {
    gtype: ?[]const u8 = null,
    rank: u32 = 0,
    tex: ?TexInfo = null,
    ptrBuf: bool = false,
    isBool: bool = false,
};

const Layout = struct {
    size: u32,
    alignment: u32,
};

const Gen = struct {
    alloc: Allocator,
    unit: *const ast.Unit,
    rep: *diag.Reporter,
    opts: Options,
    aliases: std.StringHashMap(*const ast.TypeRef),
    structs: std.StringHashMap(*const ast.StructDecl),
    enums: std.StringHashMap(*const ast.EnumDecl),
    enumConsts: std.StringHashMap(i64),
    enumBareNames: std.StringHashMap([]const u8),
    constInts: std.StringHashMap(i64),
    funcsByName: std.StringHashMap(std.ArrayList(*const ast.FunctionDecl)),
    globalsByName: std.StringHashMap(*const ast.VarDecl),
    globalSamplers: std.ArrayList(*const ast.VarDecl),
    globalSamplerBindings: std.StringHashMap(u32),
    hoistedShared: std.ArrayList(*const ast.VarDecl),
    scopes: std.ArrayList(std.StringHashMap(Sym)),
    ptr_specs: std.ArrayList(PtrHelperSpec) = .empty,
    ptr_calls: std.AutoHashMap(*const ast.Expr, PtrCallSpec),
    ptr_spec_keys: std.StringHashMap(usize),
    currentStage: types.Stage = .none,
    inEntry: bool = false,

    fn err(self: *Gen, loc: diag.Loc, comptime fmt: []const u8, args: anytype) anyerror {
        return self.rep.fail(loc, fmt, args);
    }

    fn pushScope(self: *Gen) !void {
        try self.scopes.append(self.alloc, std.StringHashMap(Sym).init(self.alloc));
    }

    fn popScope(self: *Gen) void {
        if (self.scopes.items.len > 1) _ = self.scopes.pop();
    }

    fn declare(self: *Gen, name: []const u8, sym: Sym) !void {
        const top = &self.scopes.items[self.scopes.items.len - 1];
        try top.put(name, sym);
    }

    fn lookup(self: *Gen, name: []const u8) ?Sym {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |s| return s;
        }
        return null;
    }

    fn templateTypePtr(tr: *const ast.TypeRef, idx: usize) ?*const ast.TypeRef {
        if (idx >= tr.templateArgs.len) return null;
        const arg = &tr.templateArgs[idx];
        if (std.meta.activeTag(arg.*) != .ty) return null;
        return &arg.ty;
    }

    fn textureInfoOf(self: *Gen, tr: *const ast.TypeRef) anyerror!?TexInfo {
        const ti = types.texInfo(tr.base) orelse return null;
        var info = TexInfo{ .isDepth = std.mem.startsWith(u8, tr.base, "depth") };
        info.dim = switch (ti.dim) {
            .d1 => .d1,
            .d2 => .d2,
            .d3 => .d3,
            .cube => .cube,
            .d2Array => .d2Array,
            .cubeArray => .cubeArray,
        };
        if (templateTypePtr(tr, 0)) |sub| {
            const st = try self.resolveRType(sub);
            if (std.mem.startsWith(u8, st.gtype, "uvec") or std.mem.eql(u8, st.gtype, "uint")) {
                info.sample = .u32;
            } else if (std.mem.startsWith(u8, st.gtype, "ivec") or std.mem.eql(u8, st.gtype, "int")) {
                info.sample = .i32;
            } else if (std.mem.startsWith(u8, st.gtype, "vec") or std.mem.eql(u8, st.gtype, "float")) {
                info.sample = .f32;
            }
        }
        if (tr.templateArgs.len > 1) {
            const arg = &tr.templateArgs[1];
            if (std.meta.activeTag(arg.*) == .name) {
                const n = arg.name;
                if (std.mem.endsWith(u8, n, "access::sample")) {
                    info.access = .sample;
                } else if (std.mem.endsWith(u8, n, "access::read_write")) {
                    info.access = .readWrite;
                } else if (std.mem.endsWith(u8, n, "access::write")) {
                    info.access = .write;
                } else if (std.mem.endsWith(u8, n, "access::read")) {
                    info.access = .read;
                } else {
                    return self.err(tr.loc, "invalid texture access qualifier '{s}'", .{n});
                }
            } else {
                return self.err(tr.loc, "texture '{s}' expects an access qualifier as the second argument", .{tr.base});
            }
        }
        if (info.access == .sample and (info.sample == .i32 or info.sample == .u32)) {
            return self.err(tr.loc, "texture '{s}' with integer sample type cannot use sample access", .{tr.base});
        }
        return info;
    }

    fn scalarPrefix(sc: types.Scalar) []const u8 {
        return switch (sc) {
            .bool_ => "bvec",
            .f64 => "dvec",
            .i8, .i16, .i32, .i64 => "ivec",
            .u8, .u16, .u32, .u64 => "uvec",
            else => "vec",
        };
    }

    fn scalarBase(sc: types.Scalar) []const u8 {
        return switch (sc) {
            .bool_ => "bool",
            .f64 => "double",
            .i8, .i16, .i32, .i64 => "int",
            .u8, .u16, .u32, .u64 => "uint",
            else => "float",
        };
    }

    fn scalarNameFromScalar(sc: types.Scalar) []const u8 {
        return switch (sc) {
            .bool_ => "bool",
            .f64 => "double",
            .i8, .i16, .i32, .i64 => "int",
            .u8, .u16, .u32, .u64 => "uint",
            else => "float",
        };
    }

    fn scalarFromBaseName(name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, name, "void")) return "void";
        if (std.mem.eql(u8, name, "bool")) return "bool";
        if (std.mem.eql(u8, name, "half") or std.mem.eql(u8, name, "float")) return "float";
        if (std.mem.eql(u8, name, "double")) return "double";
        if (std.mem.eql(u8, name, "int") or std.mem.eql(u8, name, "short") or std.mem.eql(u8, name, "char") or std.mem.eql(u8, name, "long") or std.mem.eql(u8, name, "atomic_int")) return "int";
        if (std.mem.eql(u8, name, "uint") or std.mem.eql(u8, name, "ushort") or std.mem.eql(u8, name, "uchar") or std.mem.eql(u8, name, "ulong") or std.mem.eql(u8, name, "atomic_uint")) return "uint";
        return null;
    }

    fn vecPrefixForBase(name: []const u8) ?[]const u8 {
        const sc = scalarFromBaseName(name) orelse return null;
        if (std.mem.eql(u8, sc, "bool")) return "bvec";
        if (std.mem.eql(u8, sc, "int")) return "ivec";
        if (std.mem.eql(u8, sc, "uint")) return "uvec";
        if (std.mem.eql(u8, sc, "double")) return "dvec";
        if (std.mem.eql(u8, sc, "float")) return "vec";
        return null;
    }

    fn resolveRType(self: *Gen, tr: *const ast.TypeRef) anyerror!RType {
        if (self.aliases.get(tr.base)) |ad| {
            var rt = try self.resolveRType(ad);
            rt.ptr += tr.ptrDepth;
            rt.isRef = rt.isRef or tr.isRef;
            if (tr.quals.space) |s| rt.space = s;
            if (tr.quals.isConst) rt.isConst = true;
            return rt;
        }
        var rt = RType{};
        rt.ptr = tr.ptrDepth;
        rt.isRef = tr.isRef;
        rt.isConst = tr.quals.isConst;
        rt.space = tr.quals.space;
        const name = tr.base;
        if (std.mem.eql(u8, name, "void")) {
            rt.isVoid = true;
            rt.gtype = "void";
            return rt;
        }
        if (std.mem.eql(u8, name, "array")) {
            const elem = templateTypePtr(tr, 0) orelse return self.err(tr.loc, "'array' needs a type argument", .{});
            var et = try self.resolveRType(elem);
            const len = try self.constU32(tr.templateArgs[1], tr.loc, "array length");
            _ = len;
            et.rank += 1;
            et.ptr += tr.ptrDepth;
            et.isRef = et.isRef or tr.isRef;
            if (tr.quals.space) |s| et.space = s;
            if (tr.quals.isConst) et.isConst = true;
            return et;
        }
        if (std.mem.eql(u8, name, "vec")) {
            const elem = templateTypePtr(tr, 0) orelse return self.err(tr.loc, "'vec' needs a scalar element type", .{});
            const sub = try self.resolveRType(elem);
            const len: u32 = try self.constU32(tr.templateArgs[1], tr.loc, "vector length");
            const prefix = if (std.mem.eql(u8, sub.gtype, "bool")) "bvec" else if (std.mem.eql(u8, sub.gtype, "double")) "dvec" else if (std.mem.eql(u8, sub.gtype, "int")) "ivec" else if (std.mem.eql(u8, sub.gtype, "uint")) "uvec" else "vec";
            rt.gtype = try std.fmt.allocPrint(self.alloc, "{s}{d}", .{ prefix, len });
            return rt;
        }
        if (std.mem.eql(u8, name, "mat")) {
            const elem = templateTypePtr(tr, 0) orelse return self.err(tr.loc, "'mat' needs a scalar element type", .{});
            const sub = try self.resolveRType(elem);
            const cols = try self.constU32(tr.templateArgs[1], tr.loc, "matrix columns");
            const rows = try self.constU32(tr.templateArgs[2], tr.loc, "matrix rows");
            const prefix = if (std.mem.eql(u8, sub.gtype, "double")) "dmat" else "mat";
            rt.gtype = try std.fmt.allocPrint(self.alloc, "{s}{d}x{d}", .{ prefix, cols, rows });
            return rt;
        }
        if (try self.textureInfoOfNoRecurse(tr)) |ti| {
            rt.tex = ti;
            return rt;
        }
        if (std.mem.eql(u8, name, "sampler")) {
            rt.isSampler = true;
            rt.gtype = "sampler";
            return rt;
        }
        if (std.mem.eql(u8, name, "atomic_uint") or std.mem.eql(u8, name, "atomic_int")) {
            rt.gtype = if (std.mem.eql(u8, name, "atomic_uint")) "uint" else "int";
            rt.isAtomic = true;
            return rt;
        }
        if (types.parseVecName(name)) |vn| {
            if (vn.scalar == .none) return self.err(tr.loc, "invalid vector type '{s}'", .{name});
            rt.gtype = try std.fmt.allocPrint(self.alloc, "{s}{d}", .{ scalarPrefix(vn.scalar), vn.len });
            return rt;
        }
        if (types.parseMatName(name)) |mn| {
            const prefix = if (mn.scalar == .f64) "dmat" else "mat";
            rt.gtype = try std.fmt.allocPrint(self.alloc, "{s}{d}x{d}", .{ prefix, mn.cols, mn.rows });
            return rt;
        }
        if (scalarFromBaseName(name)) |sc| {
            rt.gtype = sc;
            rt.isVoid = std.mem.eql(u8, sc, "void");
            return rt;
        }
        if (self.enums.get(name)) |ed| {
            rt.gtype = "int";
            if (ed.underlying) |ut| {
                const urt = try self.resolveRType(&ut);
                if (std.mem.eql(u8, urt.gtype, "uint")) rt.gtype = "uint";
            }
            return rt;
        }
        if (self.structs.get(name)) |sd| {
            _ = sd;
            rt.gtype = name;
            rt.structName = name;
            return rt;
        }
        return self.err(tr.loc, "unknown type '{s}' in GLSL output", .{name});
    }

    fn textureInfoOfNoRecurse(self: *Gen, tr: *const ast.TypeRef) anyerror!?TexInfo {
        if (types.texInfo(tr.base) == null) return null;
        return self.textureInfoOf(tr);
    }

    fn constU32(self: *Gen, arg: ast.TemplateArg, loc: diag.Loc, what: []const u8) anyerror!u32 {
        return switch (arg) {
            .expr => |e| self.evalConstU32(e, loc, what),
            else => self.err(loc, "{s} expects an integer argument", .{what}),
        };
    }

    fn evalConstU32(self: *Gen, e: *const ast.Expr, loc: diag.Loc, what: []const u8) anyerror!u32 {
        const v = self.evalConst(e) orelse return self.err(e.getLoc(), "{s} is not a constant integer expression", .{what});
        if (v < 0 or v > std.math.maxInt(u32)) return self.err(loc, "{s} is out of range", .{what});
        return @intCast(v);
    }

    fn evalConst(self: *Gen, e: *const ast.Expr) ?i64 {
        return switch (e.*) {
            .intLit => |lit| parseIntText(lit.text),
            .ident => |id| blk: {
                if (self.enumConsts.get(id.name)) |v| break :blk v;
                if (self.constInts.get(id.name)) |v| break :blk v;
                break :blk null;
            },
            .unary => |u| blk: {
                const v = self.evalConst(u.operand) orelse break :blk null;
                break :blk switch (u.op) {
                    .neg => -%v,
                    .plus => v,
                    .bitNot => ~v,
                    .logicalNot => if (v == 0) @as(i64, 1) else 0,
                    else => null,
                };
            },
            .binary => |b| blk: {
                const a = self.evalConst(b.lhs) orelse break :blk null;
                const c = self.evalConst(b.rhs) orelse break :blk null;
                break :blk switch (b.op) {
                    .add => a +% c,
                    .sub => a -% c,
                    .mul => a *% c,
                    .div => if (c == 0) null else @divTrunc(a, c),
                    .mod => if (c == 0) null else @rem(a, c),
                    .shl => if (c < 0 or c > 62) null else a << @intCast(c),
                    .shr => if (c < 0 or c > 63) null else a >> @intCast(c),
                    .bitAnd => a & c,
                    .bitOr => a | c,
                    .bitXor => a ^ c,
                    .eq => if (a == c) @as(i64, 1) else 0,
                    .ne => if (a != c) @as(i64, 1) else 0,
                    .lt => if (a < c) @as(i64, 1) else 0,
                    .gt => if (a > c) @as(i64, 1) else 0,
                    .le => if (a <= c) @as(i64, 1) else 0,
                    .ge => if (a >= c) @as(i64, 1) else 0,
                    .logicalAnd => if (a != 0 and c != 0) @as(i64, 1) else 0,
                    .logicalOr => if (a != 0 or c != 0) @as(i64, 1) else 0,
                };
            },
            .ternary => |t| blk: {
                const c = self.evalConst(t.cond) orelse break :blk null;
                break :blk if (c != 0) self.evalConst(t.then) else self.evalConst(t.else_);
            },
            .cast => |c| blk: {
                const v = self.evalConst(c.operand) orelse break :blk null;
                const rt = self.resolveRType(&c.ty) catch break :blk null;
                if (std.mem.eql(u8, rt.gtype, "uint")) break :blk @as(i64, @intCast(@as(u32, @truncate(@as(u64, @bitCast(v))))));
                if (std.mem.eql(u8, rt.gtype, "int")) break :blk @as(i64, @as(i32, @truncate(v)));
                break :blk v;
            },
            .sizeofType => |st| blk: {
                const lay = self.typeLayout(&st.ty) catch break :blk null;
                break :blk @as(i64, lay.size);
            },
            else => null,
        };
    }

    fn parseIntText(text: []const u8) ?i64 {
        var t = text;
        while (t.len > 0) {
            const c = t[t.len - 1];
            if (c == 'u' or c == 'U' or c == 'l' or c == 'L') {
                t = t[0 .. t.len - 1];
            } else break;
        }
        if (t.len == 0) return null;
        if (std.mem.startsWith(u8, t, "0x") or std.mem.startsWith(u8, t, "0X")) {
            return std.fmt.parseInt(i64, t[2..], 16) catch null;
        }
        if (std.mem.startsWith(u8, t, "0b") or std.mem.startsWith(u8, t, "0B")) {
            return std.fmt.parseInt(i64, t[2..], 2) catch null;
        }
        return std.fmt.parseInt(i64, t, 10) catch null;
    }

    fn alignUp(v: u32, a: u32) u32 {
        if (a <= 1) return v;
        return (v + a - 1) / a * a;
    }

    fn typeLayout(self: *Gen, tr: *const ast.TypeRef) anyerror!Layout {
        if (self.aliases.get(tr.base)) |ad| return self.typeLayout(ad);
        const name = tr.base;
        if (std.mem.eql(u8, name, "array")) {
            const elem = templateTypePtr(tr, 0) orelse return self.err(tr.loc, "'array' needs a type argument", .{});
            const el = try self.typeLayout(elem);
            const len: u32 = try self.constU32(tr.templateArgs[1], tr.loc, "array length");
            const stride = alignUp(el.size, el.alignment);
            return .{ .size = stride * len, .alignment = el.alignment };
        }
        if (std.mem.eql(u8, name, "vec")) {
            const elem = templateTypePtr(tr, 0) orelse return self.err(tr.loc, "'vec' needs an element type", .{});
            const sub = try self.resolveRType(elem);
            const len: u32 = try self.constU32(tr.templateArgs[1], tr.loc, "vector length");
            return vectorLayout(scalarGlslSize(sub.gtype), len);
        }
        if (std.mem.eql(u8, name, "mat")) {
            const elem = templateTypePtr(tr, 0) orelse return self.err(tr.loc, "'mat' needs an element type", .{});
            const sub = try self.resolveRType(elem);
            const cols = try self.constU32(tr.templateArgs[1], tr.loc, "matrix columns");
            const rows = try self.constU32(tr.templateArgs[2], tr.loc, "matrix rows");
            const col = vectorLayout(scalarGlslSize(sub.gtype), rows);
            return .{ .size = col.size * cols, .alignment = col.alignment };
        }
        if (types.parseVecName(name)) |vn| {
            return vectorLayout(scalarByteSize(vn.scalar), vn.len);
        }
        if (types.parseMatName(name)) |mn| {
            const col = vectorLayout(scalarByteSize(mn.scalar), mn.rows);
            return .{ .size = col.size * mn.cols, .alignment = col.alignment };
        }
        if (scalarFromBaseName(name)) |sc| {
            const v: u32 = switch (sc[0]) {
                'b' => 1,
                'd' => 8,
                else => 4,
            };
            return .{ .size = v, .alignment = v };
        }
        if (std.mem.eql(u8, name, "atomic_uint") or std.mem.eql(u8, name, "atomic_int")) return .{ .size = 4, .alignment = 4 };
        if (self.enums.get(name)) |ed| {
            if (ed.underlying) |ut| {
                const urt = try self.resolveRType(&ut);
                if (std.mem.eql(u8, urt.gtype, "uint")) return .{ .size = 4, .alignment = 4 };
            }
            return .{ .size = 4, .alignment = 4 };
        }
        if (self.structs.get(name)) |sd| {
            var off: u32 = 0;
            var maxAlign: u32 = 1;
            for (sd.fields) |f| {
                var fl = try self.typeLayout(&f.ty);
                var di = f.arrayDims.len;
                while (di > 0) {
                    di -= 1;
                    const len: u32 = @intCast(try self.evalConstU32(f.arrayDims[di], f.loc, "array size"));
                    const stride = alignUp(fl.size, fl.alignment);
                    fl = .{ .size = stride * len, .alignment = fl.alignment };
                }
                off = alignUp(off, fl.alignment);
                off += fl.size;
                if (fl.alignment > maxAlign) maxAlign = fl.alignment;
            }
            return .{ .size = alignUp(off, maxAlign), .alignment = maxAlign };
        }
        if (name.len > 0 and std.mem.eql(u8, name, "sampler")) return .{ .size = 0, .alignment = 1 };
        return .{ .size = 4, .alignment = 4 };
    }

    fn vectorLayout(scalarSize: u32, len: u32) Layout {
        if (len == 3) return .{ .size = scalarSize * 4, .alignment = scalarSize * 4 };
        return .{ .size = scalarSize * len, .alignment = scalarSize * len };
    }

    fn scalarByteSize(sc: types.Scalar) u32 {
        return sc.byteSize();
    }

    fn scalarGlslSize(gtype: []const u8) u32 {
        if (std.mem.eql(u8, gtype, "bool")) return 1;
        if (std.mem.eql(u8, gtype, "double")) return 8;
        return 4;
    }

    fn textureGlslType(info: TexInfo) []const u8 {
        const image = info.isImage();
        return switch (info.dim) {
            .d1 => if (image) "image1D" else "texture1D",
            .d2 => if (image) "image2D" else "texture2D",
            .d3 => if (image) "image3D" else "texture3D",
            .cube => if (image) "imageCube" else "textureCube",
            .d2Array => if (image) "image2DArray" else "texture2DArray",
            .cubeArray => if (image) "imageCubeArray" else "textureCubeArray",
        };
    }

    fn samplerCombinedType(info: TexInfo, compare: bool) []const u8 {
        if (compare) return switch (info.dim) {
            .d2 => "sampler2DShadow",
            .cube => "samplerCubeShadow",
            .d2Array => "sampler2DArrayShadow",
            .cubeArray => "samplerCubeArrayShadow",
            .d1, .d3 => "sampler2DShadow",
        };
        return switch (info.dim) {
            .d1 => "sampler1D",
            .d2 => "sampler2D",
            .d3 => "sampler3D",
            .cube => "samplerCube",
            .d2Array => "sampler2DArray",
            .cubeArray => "samplerCubeArray",
        };
    }

    fn imageFormat(info: TexInfo) []const u8 {
        return switch (info.sample) {
            .f16 => "rgba16f",
            .i32 => "rgba32i",
            .u32 => "rgba32u",
            .f32 => "rgba32f",
        };
    }

    fn texColorGType(info: TexInfo) []const u8 {
        if (info.dim == .d1) {
            return switch (info.sample) {
                .i32 => "int",
                .u32 => "uint",
                else => "float",
            };
        }
        return switch (info.sample) {
            .i32 => "ivec4",
            .u32 => "uvec4",
            else => "vec4",
        };
    }

    fn isGlslKeyword(name: []const u8) bool {
        const kws = [_][]const u8{
            "attribute", "const", "uniform", "varying", "buffer", "shared", "coherent", "volatile", "restrict",
            "readonly", "writeonly", "atomic_uint", "layout", "centroid", "flat", "smooth", "noperspective",
            "patch", "sample", "break", "continue", "do", "for", "while", "switch", "case", "default", "if",
            "else", "subroutine", "in", "out", "inout", "float", "double", "int", "void", "bool", "true",
            "false", "invariant", "precise", "discard", "return", "struct", "common", "partition", "active",
            "asm", "class", "union", "enum", "typedef", "template", "this", "resource", "goto", "inline",
            "noinline", "public", "static", "extern", "external", "interface", "long", "short", "half",
            "fixed", "unsigned", "superp", "input", "output", "filter", "sizeof", "cast", "namespace", "using",
            "lowp", "mediump", "highp", "precision", "packed", "snorm", "unorm",
            "vec2", "vec3", "vec4", "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4", "bvec2", "bvec3",
            "bvec4", "dvec2", "dvec3", "dvec4", "mat2", "mat3", "mat4", "mat2x2", "mat2x3", "mat2x4", "mat3x2",
            "mat3x3", "mat3x4", "mat4x2", "mat4x3", "mat4x4",
        };
        for (kws) |k| if (std.mem.eql(u8, name, k)) return true;
        return false;
    }

    fn sanitize(self: *Gen, name: []const u8) []const u8 {
        if (std.mem.indexOf(u8, name, "::") != null) {
            var buf: std.ArrayList(u8) = .empty;
            for (name) |c| {
                if (c == ':') {
                    if (buf.items.len == 0 or buf.items[buf.items.len - 1] != '_') buf.append(self.alloc, '_') catch return name;
                } else buf.append(self.alloc, c) catch return name;
            }
            return buf.items;
        }
        if (std.mem.startsWith(u8, name, "gl_")) return std.fmt.allocPrint(self.alloc, "{s}_", .{name}) catch name;
        if (isGlslKeyword(name)) return std.fmt.allocPrint(self.alloc, "{s}_", .{name}) catch name;
        return name;
    }

    fn gtypeText(self: *Gen, g: []const u8) []const u8 {
        if (self.structs.contains(g)) return self.sanitize(g);
        return g;
    }

    fn init(alloc: Allocator, unit: *const ast.Unit, rep: *diag.Reporter, opts: Options) !Gen {
        var g = Gen{
            .alloc = alloc,
            .unit = unit,
            .rep = rep,
            .opts = opts,
            .aliases = std.StringHashMap(*const ast.TypeRef).init(alloc),
            .structs = std.StringHashMap(*const ast.StructDecl).init(alloc),
            .enums = std.StringHashMap(*const ast.EnumDecl).init(alloc),
            .enumConsts = std.StringHashMap(i64).init(alloc),
            .enumBareNames = std.StringHashMap([]const u8).init(alloc),
            .constInts = std.StringHashMap(i64).init(alloc),
            .funcsByName = std.StringHashMap(std.ArrayList(*const ast.FunctionDecl)).init(alloc),
            .globalsByName = std.StringHashMap(*const ast.VarDecl).init(alloc),
            .globalSamplers = .empty,
            .globalSamplerBindings = std.StringHashMap(u32).init(alloc),
            .hoistedShared = .empty,
            .scopes = .empty,
            .ptr_specs = .empty,
            .ptr_calls = std.AutoHashMap(*const ast.Expr, PtrCallSpec).init(alloc),
            .ptr_spec_keys = std.StringHashMap(usize).init(alloc),
        };
        try g.scopes.append(alloc, std.StringHashMap(Sym).init(alloc));
        for (unit.decls) |*d| {
            switch (d.*) {
                .alias => |*a| try g.aliases.put(a.name, &a.ty),
                .struct_ => |*sd| try g.structs.put(sd.name, sd),
                .enum_ => |*ed| try g.enums.put(ed.name, ed),
                .func => |*f| {
                    const ent = try g.funcsByName.getOrPut(f.name);
                    if (!ent.found_existing) ent.value_ptr.* = .empty;
                    try ent.value_ptr.append(alloc, f);
                },
                .global => |*gv| {
                    try g.globalsByName.put(gv.name, gv);
                    if (std.mem.eql(u8, gv.ty.base, "sampler") and (gv.quals.isConstexpr or gv.quals.isConst)) {
                        try g.globalSamplers.append(alloc, gv);
                    }
                },
                else => {},
            }
        }
        for (unit.decls) |*d| {
            if (d.* != .enum_) continue;
            const ed = &d.enum_;
            var next: i64 = 0;
            for (ed.members) |m| {
                var v = next;
                if (m.value) |ve| {
                    v = g.evalConst(ve) orelse next;
                }
                const full = try std.fmt.allocPrint(alloc, "{s}::{s}", .{ ed.name, m.name });
                try g.enumConsts.put(full, v);
                if (!g.enumBareNames.contains(m.name)) try g.enumBareNames.put(m.name, full);
                next = v + 1;
            }
        }
        for (unit.decls) |*d| {
            if (d.* != .global) continue;
            const gv = &d.global;
            if (gv.init == null) continue;
            const isConst = gv.quals.isConst or gv.quals.isConstexpr or gv.quals.space == .uniform;
            if (!isConst) continue;
            const rt = g.resolveRType(&gv.ty) catch continue;
            const scalarOk = std.mem.eql(u8, rt.gtype, "int") or std.mem.eql(u8, rt.gtype, "uint");
            if (!scalarOk or rt.ptr != 0 or rt.isRef) continue;
            if (g.evalConst(gv.init.?)) |v| try g.constInts.put(gv.name, v);
        }
        const globalsScope = &g.scopes.items[0];
        for (unit.decls) |*d| {
            if (d.* != .global) continue;
            const gv = &d.global;
            if (std.mem.eql(u8, gv.ty.base, "sampler")) {
                try globalsScope.put(gv.name, .{ .kind = .sampler, .gtype = "sampler" });
            } else {
                const rt = try g.resolveRType(&gv.ty);
                try globalsScope.put(gv.name, .{ .kind = .value, .gtype = rt.gtype, .rank = rt.rank + @as(u32, @intCast(gv.arrayDims.len)) });
            }
        }
        for (unit.decls) |*d| {
            if (d.* != .func) continue;
            if (d.func.body) |body| try g.collectSharedStmt(body);
        }
        for (g.hoistedShared.items) |v| {
            const rt = try g.resolveRType(&v.ty);
            try globalsScope.put(v.name, .{ .kind = .value, .gtype = rt.gtype, .rank = rt.rank + @as(u32, @intCast(v.arrayDims.len)) });
        }
        return g;
    }

    fn collectSharedStmt(self: *Gen, s: *const ast.Stmt) anyerror!void {
        switch (s.*) {
            .block => |b| for (b.stmts) |st| try self.collectSharedStmt(st),
            .varDecl => |decls| for (decls) |v| {
                if (v.quals.space == .workgroup) {
                    if (v.init != null) return self.err(v.loc, "threadgroup variable '{s}' cannot have an initializer in GLSL output", .{v.name});
                    try self.hoistedShared.append(self.alloc, v);
                }
            },
            .ifStmt => |i| {
                try self.collectSharedStmt(i.then);
                if (i.else_) |el| try self.collectSharedStmt(el);
            },
            .forStmt => |f| {
                if (f.init) |ini| try self.collectSharedStmt(ini);
                try self.collectSharedStmt(f.body);
            },
            .whileStmt => |wh| try self.collectSharedStmt(wh.body),
            .doWhileStmt => |dw| try self.collectSharedStmt(dw.body),
            .switchStmt => |sw| try self.collectSharedStmt(sw.body),
            else => {},
        }
    }

    fn calleeBuiltinName(e: *const ast.Expr) ?[]const u8 {
        if (e.* != .call) return null;
        const c = e.call;
        if (c.callee.* != .ident) return null;
        return stripNamespace(c.callee.ident.name);
    }

    fn stripNamespace(name: []const u8) []const u8 {
        const prefixes = [_][]const u8{ "metal::", "fast::", "precise::" };
        for (prefixes) |p| {
            if (std.mem.startsWith(u8, name, p)) return name[p.len..];
        }
        return name;
    }

    fn exprUsesSimd(e: *const ast.Expr) bool {
        switch (e.*) {
            .unary => |u| return exprUsesSimd(u.operand),
            .binary => |b| return exprUsesSimd(b.lhs) or exprUsesSimd(b.rhs),
            .assign => |a| return exprUsesSimd(a.lhs) or exprUsesSimd(a.rhs),
            .ternary => |t| return exprUsesSimd(t.cond) or exprUsesSimd(t.then) or exprUsesSimd(t.else_),
            .call => |c| {
                if (calleeBuiltinName(e)) |n| {
                    if (std.mem.startsWith(u8, n, "simd_") or std.mem.eql(u8, n, "simdgroup_barrier")) return true;
                }
                if (exprUsesSimd(c.callee)) return true;
                for (c.args) |a| if (exprUsesSimd(a)) return true;
                return false;
            },
            .index => |ix| return exprUsesSimd(ix.base) or exprUsesSimd(ix.idx),
            .member => |m| return exprUsesSimd(m.base),
            .cast => |c| return exprUsesSimd(c.operand),
            .initList => |il| {
                for (il.elems) |el| if (exprUsesSimd(el)) return true;
                return false;
            },
            else => return false,
        }
    }

    fn stmtUsesSimd(s: *const ast.Stmt) bool {
        switch (s.*) {
            .block => |b| {
                for (b.stmts) |st| if (stmtUsesSimd(st)) return true;
                return false;
            },
            .varDecl => |decls| {
                for (decls) |v| if (v.init) |ini| if (exprUsesSimd(ini)) return true;
                return false;
            },
            .expr => |ex| return exprUsesSimd(ex.e),
            .ifStmt => |i| {
                if (exprUsesSimd(i.cond) or stmtUsesSimd(i.then)) return true;
                if (i.else_) |el| return stmtUsesSimd(el);
                return false;
            },
            .forStmt => |f| {
                if (f.init) |ini| if (stmtUsesSimd(ini)) return true;
                if (f.cond) |c| if (exprUsesSimd(c)) return true;
                if (f.step) |st| if (exprUsesSimd(st)) return true;
                return stmtUsesSimd(f.body);
            },
            .whileStmt => |wh| return exprUsesSimd(wh.cond) or stmtUsesSimd(wh.body),
            .doWhileStmt => |dw| return stmtUsesSimd(dw.body) or exprUsesSimd(dw.cond),
            .switchStmt => |sw| return exprUsesSimd(sw.cond) or stmtUsesSimd(sw.body),
            .returnStmt => |r| if (r.value) |v| return exprUsesSimd(v) else return false,
            else => return false,
        }
    }

    fn exprHasBuiltin(e: *const ast.Expr, names: []const []const u8) bool {
        switch (e.*) {
            .unary => |u| return exprHasBuiltin(u.operand, names),
            .binary => |b| return exprHasBuiltin(b.lhs, names) or exprHasBuiltin(b.rhs, names),
            .assign => |a| return exprHasBuiltin(a.lhs, names) or exprHasBuiltin(a.rhs, names),
            .ternary => |t| return exprHasBuiltin(t.cond, names) or exprHasBuiltin(t.then, names) or exprHasBuiltin(t.else_, names),
            .call => |c| {
                if (calleeBuiltinName(e)) |n| {
                    for (names) |want| if (std.mem.eql(u8, n, want)) return true;
                }
                if (exprHasBuiltin(c.callee, names)) return true;
                for (c.args) |a| if (exprHasBuiltin(a, names)) return true;
                return false;
            },
            .index => |ix| return exprHasBuiltin(ix.base, names) or exprHasBuiltin(ix.idx, names),
            .member => |m| return exprHasBuiltin(m.base, names),
            .cast => |c| return exprHasBuiltin(c.operand, names),
            .initList => |il| {
                for (il.elems) |el| if (exprHasBuiltin(el, names)) return true;
                return false;
            },
            else => return false,
        }
    }

    fn stmtHasBuiltin(s: *const ast.Stmt, names: []const []const u8) bool {
        switch (s.*) {
            .block => |b| {
                for (b.stmts) |st| if (stmtHasBuiltin(st, names)) return true;
                return false;
            },
            .varDecl => |decls| {
                for (decls) |v| if (v.init) |ini| if (exprHasBuiltin(ini, names)) return true;
                return false;
            },
            .expr => |ex| return exprHasBuiltin(ex.e, names),
            .ifStmt => |i| {
                if (exprHasBuiltin(i.cond, names) or stmtHasBuiltin(i.then, names)) return true;
                if (i.else_) |el| return stmtHasBuiltin(el, names);
                return false;
            },
            .forStmt => |f| {
                if (f.init) |ini| if (stmtHasBuiltin(ini, names)) return true;
                if (f.cond) |c| if (exprHasBuiltin(c, names)) return true;
                if (f.step) |st| if (exprHasBuiltin(st, names)) return true;
                return stmtHasBuiltin(f.body, names);
            },
            .whileStmt => |wh| return exprHasBuiltin(wh.cond, names) or stmtHasBuiltin(wh.body, names),
            .doWhileStmt => |dw| return stmtHasBuiltin(dw.body, names) or exprHasBuiltin(dw.cond, names),
            .switchStmt => |sw| return exprHasBuiltin(sw.cond, names) or stmtHasBuiltin(sw.body, names),
            .returnStmt => |r| if (r.value) |v| return exprHasBuiltin(v, names) else return false,
            else => return false,
        }
    }

    fn unitHasBuiltin(self: *Gen, names: []const []const u8) bool {
        for (self.unit.decls) |*d| {
            if (d.* != .func) continue;
            if (d.func.body) |b| if (stmtHasBuiltin(b, names)) return true;
        }
        return false;
    }

    fn exprUsesSatArith(e: *const ast.Expr) bool {
        switch (e.*) {
            .unary => |u| return exprUsesSatArith(u.operand),
            .binary => |b| return exprUsesSatArith(b.lhs) or exprUsesSatArith(b.rhs),
            .assign => |a| return exprUsesSatArith(a.lhs) or exprUsesSatArith(a.rhs),
            .ternary => |t| return exprUsesSatArith(t.cond) or exprUsesSatArith(t.then) or exprUsesSatArith(t.else_),
            .call => |c| {
                if (calleeBuiltinName(e)) |n| {
                    if (std.mem.eql(u8, n, "addsat") or std.mem.eql(u8, n, "subsat")) return true;
                }
                if (exprUsesSatArith(c.callee)) return true;
                for (c.args) |a| if (exprUsesSatArith(a)) return true;
                return false;
            },
            .index => |ix| return exprUsesSatArith(ix.base) or exprUsesSatArith(ix.idx),
            .member => |m| return exprUsesSatArith(m.base),
            .cast => |c| return exprUsesSatArith(c.operand),
            .initList => |il| {
                for (il.elems) |el| if (exprUsesSatArith(el)) return true;
                return false;
            },
            else => return false,
        }
    }

    fn stmtUsesSatArith(s: *const ast.Stmt) bool {
        switch (s.*) {
            .block => |b| {
                for (b.stmts) |st| if (stmtUsesSatArith(st)) return true;
                return false;
            },
            .varDecl => |decls| {
                for (decls) |v| if (v.init) |ini| if (exprUsesSatArith(ini)) return true;
                return false;
            },
            .expr => |ex| return exprUsesSatArith(ex.e),
            .ifStmt => |i| {
                if (exprUsesSatArith(i.cond) or stmtUsesSatArith(i.then)) return true;
                if (i.else_) |el| return stmtUsesSatArith(el);
                return false;
            },
            .forStmt => |f| {
                if (f.init) |ini| if (stmtUsesSatArith(ini)) return true;
                if (f.cond) |c| if (exprUsesSatArith(c)) return true;
                if (f.step) |st| if (exprUsesSatArith(st)) return true;
                return stmtUsesSatArith(f.body);
            },
            .whileStmt => |wh| return exprUsesSatArith(wh.cond) or stmtUsesSatArith(wh.body),
            .doWhileStmt => |dw| return stmtUsesSatArith(dw.body) or exprUsesSatArith(dw.cond),
            .switchStmt => |sw| return exprUsesSatArith(sw.cond) or stmtUsesSatArith(sw.body),
            .returnStmt => |r| if (r.value) |v| return exprUsesSatArith(v) else return false,
            else => return false,
        }
    }

    fn unitUsesSatArith(self: *Gen) bool {
        for (self.unit.decls) |*d| {
            if (d.* != .func) continue;
            if (d.func.body) |b| if (stmtUsesSatArith(b)) return true;
        }
        return false;
    }

    fn exprUsesAtomicCas(e: *const ast.Expr) bool {
        switch (e.*) {
            .unary => |u| return exprUsesAtomicCas(u.operand),
            .binary => |b| return exprUsesAtomicCas(b.lhs) or exprUsesAtomicCas(b.rhs),
            .assign => |a| return exprUsesAtomicCas(a.lhs) or exprUsesAtomicCas(a.rhs),
            .ternary => |t| return exprUsesAtomicCas(t.cond) or exprUsesAtomicCas(t.then) or exprUsesAtomicCas(t.else_),
            .call => |c| {
                if (calleeBuiltinName(e)) |n| {
                    if (std.mem.indexOf(u8, n, "compare_exchange") != null) return true;
                }
                if (exprUsesAtomicCas(c.callee)) return true;
                for (c.args) |a| if (exprUsesAtomicCas(a)) return true;
                return false;
            },
            .index => |ix| return exprUsesAtomicCas(ix.base) or exprUsesAtomicCas(ix.idx),
            .member => |m| return exprUsesAtomicCas(m.base),
            .cast => |c| return exprUsesAtomicCas(c.operand),
            .initList => |il| {
                for (il.elems) |el| if (exprUsesAtomicCas(el)) return true;
                return false;
            },
            else => return false,
        }
    }

    fn stmtUsesAtomicCas(s: *const ast.Stmt) bool {
        switch (s.*) {
            .block => |b| {
                for (b.stmts) |st| if (stmtUsesAtomicCas(st)) return true;
                return false;
            },
            .varDecl => |decls| {
                for (decls) |v| if (v.init) |ini| if (exprUsesAtomicCas(ini)) return true;
                return false;
            },
            .expr => |ex| return exprUsesAtomicCas(ex.e),
            .ifStmt => |i| {
                if (exprUsesAtomicCas(i.cond) or stmtUsesAtomicCas(i.then)) return true;
                if (i.else_) |el| return stmtUsesAtomicCas(el);
                return false;
            },
            .forStmt => |f| {
                if (f.init) |ini| if (stmtUsesAtomicCas(ini)) return true;
                if (f.cond) |c| if (exprUsesAtomicCas(c)) return true;
                if (f.step) |st| if (exprUsesAtomicCas(st)) return true;
                return stmtUsesAtomicCas(f.body);
            },
            .whileStmt => |wh| return exprUsesAtomicCas(wh.cond) or stmtUsesAtomicCas(wh.body),
            .doWhileStmt => |dw| return stmtUsesAtomicCas(dw.body) or exprUsesAtomicCas(dw.cond),
            .switchStmt => |sw| return exprUsesAtomicCas(sw.cond) or stmtUsesAtomicCas(sw.body),
            .returnStmt => |r| if (r.value) |v| return exprUsesAtomicCas(v) else return false,
            else => return false,
        }
    }

    fn unitUsesAtomicCas(self: *Gen) bool {
        for (self.unit.decls) |*d| {
            if (d.* != .func) continue;
            if (d.func.body) |b| if (stmtUsesAtomicCas(b)) return true;
        }
        return false;
    }

    fn unitUsesSimd(self: *Gen) bool {
        for (self.unit.decls) |*d| {
            if (d.* != .func) continue;
            const f = &d.func;
            for (f.params) |p| {
                for (p.attrs) |a| {
                    if (a.kind == .thread_index_in_simdgroup or a.kind == .threads_per_simdgroup or a.kind == .simdgroup_index_in_threadgroup) return true;
                }
            }
            if (f.body) |b| if (stmtUsesSimd(b)) return true;
        }
        return false;
    }

    fn findAttr(attrs: []const types.AttrVal, kind: types.AttrKind) ?types.AttrVal {
        for (attrs) |a| if (a.kind == kind) return a;
        return null;
    }

    fn isResourceParam(p: ast.Param) bool {
        return findAttr(p.attrs, .buffer) != null or findAttr(p.attrs, .texture) != null or findAttr(p.attrs, .sampler) != null;
    }

    fn unitHasTexture(self: *Gen, entry: *const ast.FunctionDecl) bool {
        if (types.texInfo(entry.retTy.base) != null) return true;
        for (entry.params) |p| if (types.texInfo(p.ty.base) != null) return true;
        for (self.unit.decls) |*d| {
            if (d.* != .func) continue;
            const f = &d.func;
            if (types.texInfo(f.retTy.base) != null) return true;
            for (f.params) |p| if (types.texInfo(p.ty.base) != null) return true;
        }
        return false;
    }

    fn localSize(self: *Gen, entry: *const ast.FunctionDecl) [3]u32 {
        if (self.opts.local_size) |ls| return ls;
        for (entry.attrs) |a| {
            if (a.kind == .max_total_threads_per_threadgroup and a.idx != 0) return .{ a.idx, 1, 1 };
        }
        return .{ 64, 1, 1 };
    }

    fn hasPointerParams(self: *Gen, f: *const ast.FunctionDecl) bool {
        _ = self;
        for (f.params) |p| if (p.ty.ptrDepth > 0) return true;
        return false;
    }

    fn specBaseVar(self: *Gen, pname: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, "_alloyBase_{s}", .{self.sanitize(pname)});
    }

    fn ptrOffsetText(self: *Gen, e: *const ast.Expr) anyerror![]const u8 {
        const txt = try self.exprText(e);
        return std.fmt.allocPrint(self.alloc, "int({s})", .{txt});
    }

    fn collectPtrArg(self: *Gen, e: *const ast.Expr, ctx: *std.StringHashMap(PtrCtxEntry), parts: *std.ArrayList([]const u8)) anyerror!?PtrCtxEntry {
        switch (e.*) {
            .ident => |id| return ctx.get(id.name),
            .binary => |b| {
                if (b.op == .add) {
                    if (try self.collectPtrArg(b.lhs, ctx, parts)) |root| {
                        try parts.append(self.alloc, try self.ptrOffsetText(b.rhs));
                        return root;
                    }
                    if (try self.collectPtrArg(b.rhs, ctx, parts)) |root| {
                        try parts.append(self.alloc, try self.ptrOffsetText(b.lhs));
                        return root;
                    }
                    return null;
                }
                if (b.op == .sub) {
                    if (try self.collectPtrArg(b.lhs, ctx, parts)) |root| {
                        const t = try self.ptrOffsetText(b.rhs);
                        try parts.append(self.alloc, try std.fmt.allocPrint(self.alloc, "(-{s})", .{t}));
                        return root;
                    }
                    return null;
                }
                return null;
            },
            .unary => |u| {
                if (u.op == .addrOf) {
                    switch (u.operand.*) {
                        .index => |ix| {
                            const root = (try self.collectPtrArg(ix.base, ctx, parts)) orelse return null;
                            try parts.append(self.alloc, try self.ptrOffsetText(ix.idx));
                            return root;
                        },
                        else => return null,
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    fn resolvePtrArg(self: *Gen, e: *const ast.Expr, ctx: *std.StringHashMap(PtrCtxEntry)) anyerror!?PtrArg {
        var parts: std.ArrayList([]const u8) = .empty;
        const root = (try self.collectPtrArg(e, ctx, &parts)) orelse return null;
        var cur: []const u8 = root.base orelse "";
        var has = cur.len > 0;
        for (parts.items) |pt| {
            if (has) {
                cur = try std.fmt.allocPrint(self.alloc, "({s} + {s})", .{ cur, pt });
            } else {
                cur = pt;
                has = true;
            }
        }
        if (!has) cur = "0";
        return .{ .buf = root.buf, .base_text = cur };
    }

    fn maybeSpecializeCall(self: *Gen, call_expr: *const ast.Expr, callee: *const ast.Expr, args: []*ast.Expr, ctx: *std.StringHashMap(PtrCtxEntry)) anyerror!void {
        if (callee.* != .ident) return;
        const name = stripNamespace(callee.ident.name);
        const decls = self.funcsByName.get(name) orelse return;
        var target: ?*const ast.FunctionDecl = null;
        var has_nonptr = false;
        for (decls.items) |d| {
            if (d.params.len != args.len) continue;
            if (!self.hasPointerParams(d)) {
                has_nonptr = true;
                continue;
            }
            if (target == null) target = d;
        }
        const f = target orelse return;
        const base_slice = try self.alloc.alloc([]const u8, f.params.len);
        for (base_slice) |*b| b.* = "";
        var buffers: std.ArrayList([]const u8) = .empty;
        for (f.params, 0..) |p, idx| {
            if (p.ty.ptrDepth == 0) continue;
            const parg = (try self.resolvePtrArg(args[idx], ctx)) orelse {
                if (has_nonptr) return;
                return self.err(args[idx].getLoc(), "pointer argument to helper '{s}' must come from a buffer or threadgroup array, an offset, or the address of a buffer element in GLSL output", .{f.name});
            };
            try buffers.append(self.alloc, parg.buf);
            base_slice[idx] = parg.base_text;
        }
        var kb: std.ArrayList(u8) = .empty;
        const prefix = try std.fmt.allocPrint(self.alloc, "{d}:{d}:{s}", .{ f.loc.line, f.loc.col, f.name });
        try kb.appendSlice(self.alloc, prefix);
        for (buffers.items) |b| {
            try kb.append(self.alloc, '|');
            try kb.appendSlice(self.alloc, b);
        }
        const key = kb.items;
        var spec_idx: usize = undefined;
        if (self.ptr_spec_keys.get(key)) |i| {
            spec_idx = i;
        } else {
            spec_idx = self.ptr_specs.items.len;
            const bufs_copy = try self.alloc.dupe([]const u8, buffers.items);
            const sname = try std.fmt.allocPrint(self.alloc, "_alloySpec{d}_{s}", .{ spec_idx, self.sanitize(f.name) });
            try self.ptr_specs.append(self.alloc, .{ .func = f, .name = sname, .buffers = bufs_copy });
            try self.ptr_spec_keys.put(key, spec_idx);
            var sctx = std.StringHashMap(PtrCtxEntry).init(self.alloc);
            var bi: usize = 0;
            for (f.params) |p| {
                if (p.ty.ptrDepth == 0) continue;
                const pn = p.name orelse return self.err(p.loc, "pointer parameter needs a name in GLSL output", .{});
                try sctx.put(pn, .{ .buf = bufs_copy[bi], .base = try self.specBaseVar(pn) });
                bi += 1;
            }
            if (f.body) |b| try self.scanStmtCalls(b, &sctx);
        }
        try self.ptr_calls.put(call_expr, .{ .spec_index = spec_idx, .bases = base_slice });
    }

    fn scanExprCalls(self: *Gen, e: *const ast.Expr, ctx: *std.StringHashMap(PtrCtxEntry)) anyerror!void {
        switch (e.*) {
            .unary => |u| try self.scanExprCalls(u.operand, ctx),
            .binary => |b| {
                try self.scanExprCalls(b.lhs, ctx);
                try self.scanExprCalls(b.rhs, ctx);
            },
            .assign => |a| {
                try self.scanExprCalls(a.lhs, ctx);
                try self.scanExprCalls(a.rhs, ctx);
            },
            .ternary => |t| {
                try self.scanExprCalls(t.cond, ctx);
                try self.scanExprCalls(t.then, ctx);
                try self.scanExprCalls(t.else_, ctx);
            },
            .call => |c| {
                try self.maybeSpecializeCall(e, c.callee, c.args, ctx);
                try self.scanExprCalls(c.callee, ctx);
                for (c.args) |a| try self.scanExprCalls(a, ctx);
            },
            .index => |ix| {
                try self.scanExprCalls(ix.base, ctx);
                try self.scanExprCalls(ix.idx, ctx);
            },
            .member => |m| try self.scanExprCalls(m.base, ctx),
            .cast => |c| try self.scanExprCalls(c.operand, ctx),
            .initList => |il| {
                for (il.elems) |el| try self.scanExprCalls(el, ctx);
            },
            else => {},
        }
    }

    fn scanStmtCalls(self: *Gen, s: *const ast.Stmt, ctx: *std.StringHashMap(PtrCtxEntry)) anyerror!void {
        switch (s.*) {
            .block => |b| for (b.stmts) |st| try self.scanStmtCalls(st, ctx),
            .varDecl => |decls| for (decls) |v| if (v.init) |ini| try self.scanExprCalls(ini, ctx),
            .expr => |ex| try self.scanExprCalls(ex.e, ctx),
            .ifStmt => |i| {
                try self.scanExprCalls(i.cond, ctx);
                try self.scanStmtCalls(i.then, ctx);
                if (i.else_) |el| try self.scanStmtCalls(el, ctx);
            },
            .forStmt => |f| {
                if (f.init) |ini| try self.scanStmtCalls(ini, ctx);
                if (f.cond) |c| try self.scanExprCalls(c, ctx);
                if (f.step) |st| try self.scanExprCalls(st, ctx);
                try self.scanStmtCalls(f.body, ctx);
            },
            .whileStmt => |wh| {
                try self.scanExprCalls(wh.cond, ctx);
                try self.scanStmtCalls(wh.body, ctx);
            },
            .doWhileStmt => |dw| {
                try self.scanStmtCalls(dw.body, ctx);
                try self.scanExprCalls(dw.cond, ctx);
            },
            .switchStmt => |sw| {
                try self.scanExprCalls(sw.cond, ctx);
                try self.scanStmtCalls(sw.body, ctx);
            },
            .caseStmt => |cs| if (cs.value) |v| try self.scanExprCalls(v, ctx),
            .returnStmt => |r| if (r.value) |v| try self.scanExprCalls(v, ctx),
            else => {},
        }
    }

    fn collectHelperSpecs(self: *Gen, entry: *const ast.FunctionDecl) anyerror!void {
        var ctx = std.StringHashMap(PtrCtxEntry).init(self.alloc);
        for (entry.params) |p| {
            if (findAttr(p.attrs, .buffer) == null) continue;
            if (p.ty.ptrDepth == 0) continue;
            const pn = p.name orelse continue;
            try ctx.put(pn, .{ .buf = try std.fmt.allocPrint(self.alloc, "{s}", .{self.sanitize(pn)}), .base = null });
        }
        for (self.hoistedShared.items) |v| {
            try ctx.put(v.name, .{ .buf = try std.fmt.allocPrint(self.alloc, "{s}", .{self.sanitize(v.name)}), .base = null });
        }
        if (entry.body) |b| try self.scanStmtCalls(b, &ctx);
    }

    fn writeSpecSignature(self: *Gen, w: *Writer, spec: PtrHelperSpec, suffix: []const u8) anyerror!void {
        const f = spec.func;
        const rt = try self.resolveRType(&f.retTy);
        if (rt.ptr != 0 or rt.isRef) return self.err(f.loc, "function '{s}' cannot return a pointer or reference in GLSL output", .{f.name});
        if (rt.rank != 0) return self.err(f.loc, "function '{s}' cannot return an array in GLSL output", .{f.name});
        try self.writeRTypeBase(w, rt);
        try w.writeByte(' ');
        try w.writeAll(spec.name);
        try w.writeAll(suffix);
        try w.writeByte('(');
        var first = true;
        for (f.params) |p| {
            if (!first) try w.writeAll(", ");
            if (p.ty.ptrDepth > 0) {
                const pn = p.name orelse return self.err(p.loc, "pointer parameter needs a name in GLSL output", .{});
                try w.print("int {s}", .{try self.specBaseVar(pn)});
            } else {
                try self.writeHelperParam(w, p);
            }
            first = false;
        }
        try w.writeByte(')');
    }

    fn writeSpecFunction(self: *Gen, w: *Writer, spec: PtrHelperSpec) anyerror!void {
        const f = spec.func;
        const body = f.body orelse return;
        try self.pushScope();
        defer self.popScope();
        var bi: usize = 0;
        for (f.params) |p| {
            const pname = p.name orelse continue;
            const rt = try self.resolveRType(&p.ty);
            if (p.ty.ptrDepth > 0) {
                try self.declare(pname, .{ .kind = .buffer_array, .gtype = rt.gtype, .buf_name = spec.buffers[bi], .buf_base = try self.specBaseVar(pname) });
                bi += 1;
            } else if (rt.tex) |ti| {
                try self.declare(pname, .{ .kind = .texture, .gtype = texColorGType(ti), .tex = ti });
            } else if (rt.isSampler) {
                try self.declare(pname, .{ .kind = .sampler, .gtype = "sampler" });
            } else {
                try self.declare(pname, .{ .kind = .value, .gtype = rt.gtype, .rank = rt.rank + @as(u32, @intCast(p.arrayDims.len)) });
            }
        }
        try self.writeSpecSignature(w, spec, "");
        try w.writeByte(' ');
        try self.writeStmt(w, body, 0);
        try w.writeByte('\n');
    }

    fn selectEntry(self: *Gen) anyerror!*const ast.FunctionDecl {
        if (self.opts.entry) |want| {
            for (self.unit.decls) |*d| {
                if (d.* == .func and d.func.stage != .none and std.mem.eql(u8, d.func.name, want)) return &d.func;
            }
            return self.err(.{ .line = 1, .col = 1 }, "entry point '{s}' was not found", .{want});
        }
        var found: ?*const ast.FunctionDecl = null;
        for (self.unit.decls) |*d| {
            if (d.* != .func or d.func.stage == .none) continue;
            if (found != null) {
                if (self.opts.check_only) break;
                return self.err(d.func.loc, "shader has more than one entry point; select one with --entry", .{});
            }
            found = &d.func;
        }
        return found orelse self.err(.{ .line = 1, .col = 1 }, "shader has no vertex, fragment or kernel entry point", .{});
    }

    fn run(self: *Gen) anyerror![]u8 {
        const entry = try self.selectEntry();
        var maxSampler: u32 = 0;
        var hasSamplerParam = false;
        for (entry.params) |p| {
            for (p.attrs) |a| {
                if (a.kind == .sampler) {
                    hasSamplerParam = true;
                    if (a.idx > maxSampler) maxSampler = a.idx;
                }
            }
        }
        var nextBinding: u32 = if (hasSamplerParam) maxSampler + 1 else 0;
        for (self.globalSamplers.items) |gv| {
            try self.globalSamplerBindings.put(gv.name, nextBinding);
            nextBinding += 1;
        }
        self.currentStage = entry.stage;
        try self.collectHelperSpecs(entry);
        const hasTexture = self.unitHasTexture(entry);
        const usesSimd = self.unitUsesSimd();
        const usesCas = self.unitUsesAtomicCas();
        const usesSat = self.unitUsesSatArith();
        const usesErf = self.unitHasBuiltin(&.{ "erf", "erfc" });

        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;

        try w.writeAll("#version 450\n");
        if (hasTexture) try w.writeAll("#extension GL_EXT_samplerless_texture_functions : require\n");
        if (usesSimd) {
            try w.writeAll("#extension GL_KHR_shader_subgroup_basic : require\n");
            try w.writeAll("#extension GL_KHR_shader_subgroup_arithmetic : require\n");
            try w.writeAll("#extension GL_KHR_shader_subgroup_ballot : require\n");
            try w.writeAll("#extension GL_KHR_shader_subgroup_shuffle : require\n");
        }
        if (usesCas) {
            try w.writeAll("bool alloyAtomicCAS(uint old, inout uint expected) {\n    bool ok = old == expected;\n    if (!ok) expected = old;\n    return ok;\n}\n");
            try w.writeAll("bool alloyAtomicCAS(int old, inout int expected) {\n    bool ok = old == expected;\n    if (!ok) expected = old;\n    return ok;\n}\n");
        }
        if (usesSat) {
            try w.writeAll("int alloyAddSat(int a, int b) {\n    if (b > 0 && a > 2147483647 - b) return 2147483647;\n    if (b < 0 && a < (-2147483647 - 1) - b) return -2147483647 - 1;\n    return a + b;\n}\n");
            try w.writeAll("uint alloyAddSat(uint a, uint b) {\n    return (a > 4294967295u - b) ? 4294967295u : a + b;\n}\n");
            try w.writeAll("int alloySubSat(int a, int b) {\n    if (b < 0 && a > 2147483647 + b) return 2147483647;\n    if (b > 0 && a < (-2147483647 - 1) + b) return -2147483647 - 1;\n    return a - b;\n}\n");
            try w.writeAll("uint alloySubSat(uint a, uint b) {\n    return (a < b) ? 0u : a - b;\n}\n");
            const vec_types = [_][]const u8{ "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4" };
            const components = "xyzw";
            for (vec_types) |ct| {
                const n: usize = ct[ct.len - 1] - '0';
                for ([_][]const u8{ "alloyAddSat", "alloySubSat" }) |fn_name| {
                    try w.print("{s} {s}({s} a, {s} b) {{ return {s}(", .{ ct, fn_name, ct, ct, ct });
                    var ci: usize = 0;
                    while (ci < n) : (ci += 1) {
                        if (ci > 0) try w.writeAll(", ");
                        try w.print("{s}(a.{c}, b.{c})", .{ fn_name, components[ci], components[ci] });
                    }
                    try w.writeAll("); }\n");
                }
            }
        }
        if (usesErf) {
            try w.writeAll("float alloyErf(float x) {\n    float ax = abs(x);\n    float t = 1.0 / (1.0 + 0.3275911 * ax);\n    float y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * exp(-ax * ax);\n    return sign(x) * y;\n}\n");
            try w.writeAll("float alloyErfc(float x) {\n    float ax = abs(x);\n    float t = 1.0 / (1.0 + 0.3275911 * ax);\n    float y = (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * exp(-ax * ax);\n    return x >= 0.0 ? y : 2.0 - y;\n}\n");
            const fvecs = [_][]const u8{ "vec2", "vec3", "vec4" };
            const components = "xyzw";
            for (fvecs) |ct| {
                const n: usize = ct[ct.len - 1] - '0';
                for ([_][]const u8{ "alloyErf", "alloyErfc" }) |fn_name| {
                    try w.print("{s} {s}({s} v) {{ return {s}(", .{ ct, fn_name, ct, ct });
                    var ci: usize = 0;
                    while (ci < n) : (ci += 1) {
                        if (ci > 0) try w.writeAll(", ");
                        try w.print("{s}(v.{c})", .{ fn_name, components[ci] });
                    }
                    try w.writeAll("); }\n");
                }
            }
        }
        try w.writeByte('\n');

        for (self.unit.decls) |*d| {
            if (d.* == .struct_) {
                try self.writeStruct(w, &d.struct_);
                try w.writeByte('\n');
            }
        }
        for (self.unit.decls) |*d| {
            if (d.* == .enum_) try self.writeEnumConstants(w, &d.enum_);
        }
        for (self.unit.decls) |*d| {
            if (d.* == .global) try self.writeGlobalVar(w, &d.global, entry.stage);
        }
        for (self.hoistedShared.items) |v| try self.writeSharedDecl(w, v);
        for (self.globalSamplers.items) |gv| try self.writeGlobalSampler(w, gv);
        for (entry.params) |p| {
            if (isResourceParam(p)) try self.writeResourceGlobal(w, p);
        }
        try self.writeStageGlobals(w, entry);
        try w.writeByte('\n');

        for (self.unit.decls) |*d| {
            if (d.* == .func and d.func.stage == .none and !self.hasPointerParams(&d.func)) {
                try self.writeFunctionSignature(w, &d.func, false);
                try w.writeAll(";\n");
            }
        }
        for (self.ptr_specs.items) |spec| {
            try self.writeSpecSignature(w, spec, "");
            try w.writeAll(";\n");
        }
        try w.writeByte('\n');
        for (self.unit.decls) |*d| {
            if (d.* == .func and d.func.stage == .none and d.func.body != null and !self.hasPointerParams(&d.func)) {
                try self.writeHelperFunction(w, &d.func);
                try w.writeByte('\n');
            }
        }
        for (self.ptr_specs.items) |spec| {
            try self.writeSpecFunction(w, spec);
            try w.writeByte('\n');
        }
        try self.writeEntryFunction(w, entry);
        try w.writeByte('\n');
        if (entry.stage == .kernel) {
            const ls = self.localSize(entry);
            try w.print("layout(local_size_x = {d}, local_size_y = {d}, local_size_z = {d}) in;\n", .{ ls[0], ls[1], ls[2] });
        }
        try self.writeMain(w, entry);

        var list = aw.toArrayList();
        return list.toOwnedSlice(self.alloc);
    }

    fn collectDims(self: *Gen, tr: *const ast.TypeRef, dims: *std.ArrayList(u32)) anyerror!void {
        if (self.aliases.get(tr.base)) |ad| {
            try self.collectDims(ad, dims);
            return;
        }
        if (std.mem.eql(u8, tr.base, "array")) {
            const elem = templateTypePtr(tr, 0) orelse return self.err(tr.loc, "'array' needs a type argument", .{});
            const v = try self.constU32(tr.templateArgs[1], tr.loc, "array length");
            try dims.append(self.alloc, v);
            try self.collectDims(elem, dims);
        }
    }

    fn writeGType(self: *Gen, w: *Writer, gtype: []const u8) !void {
        if (self.structs.contains(gtype)) {
            try w.writeAll(self.sanitize(gtype));
        } else {
            try w.writeAll(gtype);
        }
    }

    fn writeRTypeBase(self: *Gen, w: *Writer, rt: RType) !void {
        if (rt.tex) |ti| {
            try w.writeAll(textureGlslType(ti));
        } else if (rt.isSampler) {
            try w.writeAll("sampler");
        } else {
            try self.writeGType(w, rt.gtype);
        }
    }

    fn writeDecl(self: *Gen, w: *Writer, tr: *const ast.TypeRef, name: []const u8, extraDims: []*ast.Expr) anyerror!void {
        const rt = try self.resolveRType(tr);
        try self.writeRTypeBase(w, rt);
        try w.writeByte(' ');
        try w.writeAll(self.sanitize(name));
        var dims: std.ArrayList(u32) = .empty;
        try self.collectDims(tr, &dims);
        for (extraDims) |e| {
            const v = try self.evalConstU32(e, e.getLoc(), "array size");
            try dims.append(self.alloc, v);
        }
        for (dims.items) |d| try w.print("[{d}]", .{d});
    }

    fn structDeclFor(self: *Gen, tr: *const ast.TypeRef) ?*const ast.StructDecl {
        if (self.structs.get(tr.base)) |sd| return sd;
        if (self.aliases.get(tr.base)) |ad| return self.structDeclFor(ad);
        return null;
    }

    fn writeStruct(self: *Gen, w: *Writer, sd: *const ast.StructDecl) anyerror!void {
        try w.print("struct {s} {{\n", .{self.sanitize(sd.name)});
        for (sd.fields) |f| {
            const rt = try self.resolveRType(&f.ty);
            if (rt.ptr != 0 or rt.isRef) return self.err(f.loc, "pointer or reference field '{s}' is not supported in GLSL output", .{f.name});
            if (rt.tex != null or rt.isSampler) return self.err(f.loc, "texture or sampler field '{s}' is not supported in GLSL output", .{f.name});
            try w.writeAll("    ");
            try self.writeDecl(w, &f.ty, f.name, f.arrayDims);
            try w.writeAll(";\n");
        }
        try w.writeAll("};\n");
    }

    fn writeEnumConstants(self: *Gen, w: *Writer, ed: *const ast.EnumDecl) anyerror!void {
        var isUint = false;
        if (ed.underlying) |ut| {
            const urt = try self.resolveRType(&ut);
            if (std.mem.eql(u8, urt.gtype, "uint")) isUint = true;
        }
        var next: i64 = 0;
        for (ed.members) |m| {
            var v = next;
            if (m.value) |ve| {
                v = self.evalConst(ve) orelse next;
            }
            const full = try std.fmt.allocPrint(self.alloc, "{s}_{s}", .{ ed.name, m.name });
            try w.print("const {s} {s} = {d};\n", .{ if (isUint) "uint" else "int", self.sanitize(full), v });
            next = v + 1;
        }
    }

    fn writeGlobalVar(self: *Gen, w: *Writer, gv: *const ast.VarDecl, stage: types.Stage) anyerror!void {
        if (std.mem.eql(u8, gv.ty.base, "sampler")) return;
        if (gv.quals.space == .workgroup) {
            if (stage != .kernel) return self.err(gv.loc, "threadgroup variable '{s}' is only valid in a kernel", .{gv.name});
            try self.writeSharedDecl(w, gv);
            return;
        }
        if (gv.quals.space == .storage) return self.err(gv.loc, "device global variable '{s}' is not supported in GLSL output; pass a buffer parameter", .{gv.name});
        const rt = try self.resolveRType(&gv.ty);
        if (rt.ptr != 0 or rt.isRef) return self.err(gv.loc, "pointer global '{s}' is not supported in GLSL output", .{gv.name});
        if (rt.tex != null or rt.isSampler) return self.err(gv.loc, "global '{s}' of opaque type is not supported in GLSL output", .{gv.name});
        if (gv.quals.isStatic) return self.err(gv.loc, "static global '{s}' is not supported in GLSL output", .{gv.name});
        const isConst = gv.quals.isConst or gv.quals.isConstexpr or gv.quals.space == .uniform;
        if (isConst) try w.writeAll("const ");
        try self.writeDecl(w, &gv.ty, gv.name, gv.arrayDims);
        if (gv.init) |ini| {
            try w.writeAll(" = ");
            try self.writeExpr(w, ini, 1);
        } else if (isConst) {
            return self.err(gv.loc, "constant global '{s}' needs an initializer in GLSL output", .{gv.name});
        }
        try w.writeAll(";\n");
    }

    fn writeGlobalSampler(self: *Gen, w: *Writer, gv: *const ast.VarDecl) anyerror!void {
        const binding = self.globalSamplerBindings.get(gv.name) orelse 0;
        try w.print("layout(set = 2, binding = {d}) uniform sampler {s};\n", .{ binding, self.sanitize(gv.name) });
    }

    fn writeSharedDecl(self: *Gen, w: *Writer, v: *const ast.VarDecl) anyerror!void {
        try w.writeAll("shared ");
        try self.writeDecl(w, &v.ty, v.name, v.arrayDims);
        try w.writeAll(";\n");
    }

    fn writeResourceGlobal(self: *Gen, w: *Writer, p: ast.Param) anyerror!void {
        if (findAttr(p.attrs, .buffer)) |b| {
            const rt = try self.resolveRType(&p.ty);
            if (rt.tex != null or rt.isSampler) return self.err(p.loc, "buffer parameter '{s}' cannot have an opaque type", .{p.name orelse "?"});
            const pname = p.name orelse return self.err(p.loc, "resource parameter needs a name in GLSL output", .{});
            const blockName = try std.fmt.allocPrint(self.alloc, "AlloyBlock_{s}", .{self.sanitize(pname)});
            const readonly = rt.space == .uniform or rt.isConst;
            if (p.ty.ptrDepth > 0) {
                if (readonly) {
                    try w.print("layout(set = 0, binding = {d}, std430) readonly buffer {s} {{ {s} {s}[]; }};\n", .{ b.idx, blockName, self.gtypeText(rt.gtype), self.sanitize(pname) });
                } else {
                    try w.print("layout(set = 0, binding = {d}, std430) buffer {s} {{ {s} {s}[]; }};\n", .{ b.idx, blockName, self.gtypeText(rt.gtype), self.sanitize(pname) });
                }
            } else if (p.ty.isRef) {
                if (readonly) {
                    try w.print("layout(set = 0, binding = {d}, std140) uniform {s} {{ {s} {s}; }};\n", .{ b.idx, blockName, self.gtypeText(rt.gtype), self.sanitize(pname) });
                } else {
                    try w.print("layout(set = 0, binding = {d}, std430) buffer {s} {{ {s} {s}; }};\n", .{ b.idx, blockName, self.gtypeText(rt.gtype), self.sanitize(pname) });
                }
            } else {
                return self.err(p.loc, "buffer parameter '{s}' must be a pointer or reference", .{pname});
            }
            return;
        }
        if (findAttr(p.attrs, .texture)) |t| {
            const info = (try self.textureInfoOf(&p.ty)) orelse return self.err(p.loc, "texture parameter has an invalid texture type", .{});
            const pname = p.name orelse return self.err(p.loc, "texture parameter needs a name in GLSL output", .{});
            if (info.isImage()) {
                const acc = if (info.access == .write) "writeonly " else "";
                try w.print("layout(set = 1, binding = {d}, {s}) uniform {s}{s} {s};\n", .{ t.idx, imageFormat(info), acc, textureGlslType(info), self.sanitize(pname) });
            } else {
                try w.print("layout(set = 1, binding = {d}) uniform {s} {s};\n", .{ t.idx, textureGlslType(info), self.sanitize(pname) });
            }
            return;
        }
        if (findAttr(p.attrs, .sampler)) |s| {
            const pname = p.name orelse return self.err(p.loc, "sampler parameter needs a name in GLSL output", .{});
            try w.print("layout(set = 2, binding = {d}) uniform sampler {s};\n", .{ s.idx, self.sanitize(pname) });
            return;
        }
        return self.err(p.loc, "unsupported resource parameter in GLSL output", .{});
    }

    fn writeStageGlobals(self: *Gen, w: *Writer, entry: *const ast.FunctionDecl) anyerror!void {
        switch (entry.stage) {
            .vertex => {
                for (entry.params) |p| {
                    if (findAttr(p.attrs, .stage_in) != null) {
                        const pname = p.name orelse return self.err(p.loc, "stage_in parameter needs a name", .{});
                        _ = pname;
                        const sd = self.structDeclFor(&p.ty) orelse return self.err(p.loc, "stage_in parameter must have a struct type", .{});
                        for (sd.fields) |f| {
                            const a = findAttr(f.attrs, .attribute) orelse return self.err(f.loc, "vertex stage_in field '{s}' needs [[attribute(n)]]", .{f.name});
                            const inName = try std.fmt.allocPrint(self.alloc, "_in_{s}", .{self.sanitize(f.name)});
                            try w.print("layout(location = {d}) in ", .{a.idx});
                            try self.writeDeclWithLiteralName(w, &f.ty, inName, f.arrayDims);
                            try w.writeAll(";\n");
                        }
                    } else if (findAttr(p.attrs, .attribute)) |a| {
                        const pname = p.name orelse return self.err(p.loc, "attribute parameter needs a name", .{});
                        const inName = try std.fmt.allocPrint(self.alloc, "_in_{s}", .{self.sanitize(pname)});
                        try w.print("layout(location = {d}) in ", .{a.idx});
                        try self.writeDeclWithLiteralName(w, &p.ty, inName, p.arrayDims);
                        try w.writeAll(";\n");
                    }
                }
                try self.writeVertexOutputGlobals(w, entry.retTy);
            },
            .fragment => {
                for (entry.params) |p| {
                    if (findAttr(p.attrs, .stage_in) != null) {
                        const sd = self.structDeclFor(&p.ty) orelse return self.err(p.loc, "stage_in parameter must have a struct type", .{});
                        var loc: u32 = 0;
                        for (sd.fields) |f| {
                            if (isBuiltinStageField(f.attrs)) continue;
                            const inName = try std.fmt.allocPrint(self.alloc, "_in_{s}", .{self.sanitize(f.name)});
                            try w.print("layout(location = {d}) in ", .{loc});
                            try self.writeDeclWithLiteralName(w, &f.ty, inName, f.arrayDims);
                            try w.writeAll(";\n");
                            loc += 1;
                        }
                    } else if (findAttr(p.attrs, .attribute)) |a| {
                        const pname = p.name orelse return self.err(p.loc, "attribute parameter needs a name", .{});
                        const inName = try std.fmt.allocPrint(self.alloc, "_in_{s}", .{self.sanitize(pname)});
                        try w.print("layout(location = {d}) in ", .{a.idx});
                        try self.writeDeclWithLiteralName(w, &p.ty, inName, p.arrayDims);
                        try w.writeAll(";\n");
                    }
                }
                try self.writeFragmentOutputGlobals(w, entry.retTy);
            },
            .kernel => {},
            .none => {},
        }
    }

    fn isBuiltinStageField(attrs: []const types.AttrVal) bool {
        for (attrs) |a| {
            switch (a.kind) {
                .position, .point_size, .front_facing, .sample_id => return true,
                else => {},
            }
        }
        return false;
    }

    fn writeDeclWithLiteralName(self: *Gen, w: *Writer, tr: *const ast.TypeRef, literalName: []const u8, extraDims: []*ast.Expr) anyerror!void {
        const rt = try self.resolveRType(tr);
        try self.writeGType(w, rt.gtype);
        try w.writeByte(' ');
        try w.writeAll(literalName);
        var dims: std.ArrayList(u32) = .empty;
        try self.collectDims(tr, &dims);
        for (extraDims) |e| {
            const v = try self.evalConstU32(e, e.getLoc(), "array size");
            try dims.append(self.alloc, v);
        }
        for (dims.items) |d| try w.print("[{d}]", .{d});
    }

    fn writeVertexOutputGlobals(self: *Gen, w: *Writer, retTy: ast.TypeRef) anyerror!void {
        const sd = self.structDeclFor(&retTy) orelse return;
        var loc: u32 = 0;
        for (sd.fields) |f| {
            if (findAttr(f.attrs, .position) != null or findAttr(f.attrs, .point_size) != null) continue;
            const outName = try std.fmt.allocPrint(self.alloc, "_out_{s}", .{self.sanitize(f.name)});
            try w.print("layout(location = {d}) out ", .{loc});
            try self.writeDeclWithLiteralName(w, &f.ty, outName, f.arrayDims);
            try w.writeAll(";\n");
            loc += 1;
        }
    }

    fn writeFragmentOutputGlobals(self: *Gen, w: *Writer, retTy: ast.TypeRef) anyerror!void {
        if (std.mem.eql(u8, retTy.base, "void")) return;
        if (self.structDeclFor(&retTy)) |sd| {
            for (sd.fields) |f| {
                if (findAttr(f.attrs, .depth)) |_| continue;
                const c = findAttr(f.attrs, .color) orelse return self.err(f.loc, "fragment output field '{s}' needs [[color(n)]] or [[depth]] in GLSL output", .{f.name});
                const outName = try std.fmt.allocPrint(self.alloc, "_out_{s}", .{self.sanitize(f.name)});
                try w.print("layout(location = {d}) out ", .{c.idx});
                try self.writeDeclWithLiteralName(w, &f.ty, outName, f.arrayDims);
                try w.writeAll(";\n");
            }
        } else {
            try w.writeAll("layout(location = 0) out vec4 _alloy_color;\n");
        }
    }

    fn writeHelperParam(self: *Gen, w: *Writer, p: ast.Param) anyerror!void {
        const rt = try self.resolveRType(&p.ty);
        if (rt.ptr != 0) return self.err(p.loc, "GLSL output does not support pointer parameter '{s}'", .{p.name orelse "?"});
        if (rt.tex) |ti| {
            try w.writeAll(textureGlslType(ti));
        } else if (rt.isSampler) {
            try w.writeAll("sampler");
        } else {
            if (rt.isRef) {
                const mutable = !(rt.isConst or rt.space == .uniform);
                if (mutable) try w.writeAll("inout ") else try w.writeAll("in ");
            }
            try w.writeAll(self.gtypeText(rt.gtype));
        }
        if (p.name) |n| {
            try w.writeByte(' ');
            try w.writeAll(self.sanitize(n));
        }
        var dims: std.ArrayList(u32) = .empty;
        try self.collectDims(&p.ty, &dims);
        for (p.arrayDims) |e| {
            const v = try self.evalConstU32(e, e.getLoc(), "array size");
            try dims.append(self.alloc, v);
        }
        for (dims.items) |d| try w.print("[{d}]", .{d});
    }

    fn writeFunctionSignature(self: *Gen, w: *Writer, f: *const ast.FunctionDecl, entry_like: bool) anyerror!void {
        _ = entry_like;
        const rt = try self.resolveRType(&f.retTy);
        if (rt.ptr != 0 or rt.isRef) return self.err(f.loc, "function '{s}' cannot return a pointer or reference in GLSL output", .{f.name});
        if (rt.rank != 0) return self.err(f.loc, "function '{s}' cannot return an array in GLSL output", .{f.name});
        if (rt.tex != null) return self.err(f.loc, "function '{s}' cannot return a texture in GLSL output", .{f.name});
        try self.writeRTypeBase(w, rt);
        try w.writeByte(' ');
        try w.writeAll(self.sanitize(f.name));
        try w.writeByte('(');
        for (f.params, 0..) |p, idx| {
            if (idx > 0) try w.writeAll(", ");
            try self.writeHelperParam(w, p);
        }
        try w.writeByte(')');
    }

    fn entryFuncName(self: *Gen, f: *const ast.FunctionDecl) []const u8 {
        if (std.mem.eql(u8, f.name, "main")) return "_alloy_entry_main";
        return self.sanitize(f.name);
    }

    fn declareHelperParams(self: *Gen, f: *const ast.FunctionDecl) anyerror!void {
        for (f.params) |p| {
            const pname = p.name orelse continue;
            const rt = try self.resolveRType(&p.ty);
            if (rt.tex) |ti| {
                try self.declare(pname, .{ .kind = .texture, .gtype = texColorGType(ti), .tex = ti });
            } else if (rt.isSampler) {
                try self.declare(pname, .{ .kind = .sampler, .gtype = "sampler" });
            } else {
                try self.declare(pname, .{ .kind = .value, .gtype = rt.gtype, .rank = rt.rank + @as(u32, @intCast(p.arrayDims.len)) });
            }
        }
    }

    fn writeHelperFunction(self: *Gen, w: *Writer, f: *const ast.FunctionDecl) anyerror!void {
        const body = f.body orelse return;
        try self.pushScope();
        defer self.popScope();
        try self.declareHelperParams(f);
        try self.writeFunctionSignature(w, f, false);
        try w.writeByte(' ');
        try self.writeStmt(w, body, 0);
        try w.writeByte('\n');
    }

    fn writeKeptParam(self: *Gen, w: *Writer, p: ast.Param) anyerror!void {
        const pname = p.name orelse return self.err(p.loc, "entry parameter needs a name in GLSL output", .{});
        try self.writeDecl(w, &p.ty, pname, p.arrayDims);
    }

    fn declareEntryParams(self: *Gen, f: *const ast.FunctionDecl) anyerror!void {
        for (f.params) |p| {
            const pname = p.name orelse continue;
            const rt = try self.resolveRType(&p.ty);
            if (findAttr(p.attrs, .buffer) != null) {
                if (p.ty.ptrDepth > 0) {
                    try self.declare(pname, .{ .kind = .buffer_array, .gtype = rt.gtype });
                } else {
                    try self.declare(pname, .{ .kind = .buffer_ref, .gtype = rt.gtype, .rank = rt.rank });
                }
            } else if (findAttr(p.attrs, .texture) != null) {
                const info = (try self.textureInfoOf(&p.ty)) orelse return self.err(p.loc, "texture parameter has an invalid texture type", .{});
                try self.declare(pname, .{ .kind = .texture, .gtype = texColorGType(info), .tex = info });
            } else if (findAttr(p.attrs, .sampler) != null) {
                try self.declare(pname, .{ .kind = .sampler, .gtype = "sampler" });
            } else {
                if (rt.tex) |ti| {
                    try self.declare(pname, .{ .kind = .texture, .gtype = texColorGType(ti), .tex = ti });
                } else if (rt.isSampler) {
                    try self.declare(pname, .{ .kind = .sampler, .gtype = "sampler" });
                } else {
                    try self.declare(pname, .{ .kind = .value, .gtype = rt.gtype, .rank = rt.rank + @as(u32, @intCast(p.arrayDims.len)) });
                }
            }
        }
    }

    fn writeEntryFunction(self: *Gen, w: *Writer, f: *const ast.FunctionDecl) anyerror!void {
        const body = f.body orelse return self.err(f.loc, "entry point '{s}' needs a body in GLSL output", .{f.name});
        try self.pushScope();
        defer self.popScope();
        try self.declareEntryParams(f);
        const rt = try self.resolveRType(&f.retTy);
        if (rt.ptr != 0 or rt.isRef) return self.err(f.loc, "entry point cannot return a pointer or reference", .{});
        if (rt.rank != 0) return self.err(f.loc, "entry point cannot return an array", .{});
        if (rt.tex != null) return self.err(f.loc, "entry point cannot return a texture", .{});
        try self.writeRTypeBase(w, rt);
        try w.writeByte(' ');
        try w.writeAll(self.entryFuncName(f));
        try w.writeByte('(');
        var firstParam = true;
        for (f.params) |p| {
            if (isResourceParam(p)) continue;
            if (!firstParam) try w.writeAll(", ");
            firstParam = false;
            try self.writeKeptParam(w, p);
        }
        try w.writeAll(") ");
        try self.writeStmt(w, body, 0);
        try w.writeByte('\n');
    }

    fn convertScalarExpr(self: *Gen, raw: []const u8, rawType: []const u8, target: []const u8) ![]const u8 {
        if (std.mem.eql(u8, rawType, target)) return raw;
        return std.fmt.allocPrint(self.alloc, "{s}({s})", .{ target, raw });
    }

    fn convertVecExpr(self: *Gen, raw: []const u8, rawType: []const u8, target: []const u8) ![]const u8 {
        if (std.mem.eql(u8, rawType, target)) return raw;
        return std.fmt.allocPrint(self.alloc, "{s}({s})", .{ target, raw });
    }

    fn builtinInputExpr(self: *Gen, attr: types.AttrVal, rt: RType) anyerror![]const u8 {
        const target = rt.gtype;
        switch (attr.kind) {
            .vertex_id, .vertex_index => return self.convertScalarExpr("gl_VertexIndex", "int", target),
            .instance_id, .instance_index => return self.convertScalarExpr("gl_InstanceIndex", "int", target),
            .position => {
                if (std.mem.eql(u8, target, "vec4")) return "gl_FragCoord";
                if (std.mem.eql(u8, target, "vec3")) return "gl_FragCoord.xyz";
                if (std.mem.eql(u8, target, "vec2")) return "gl_FragCoord.xy";
                if (std.mem.eql(u8, target, "float")) return "gl_FragCoord.x";
                return std.fmt.allocPrint(self.alloc, "{s}(gl_FragCoord)", .{target});
            },
            .front_facing => return self.convertScalarExpr("gl_FrontFacing", "bool", target),
            .sample_id => return self.convertScalarExpr("gl_SampleID", "int", target),
            .thread_position_in_grid => return self.vecBuiltinExpr("gl_GlobalInvocationID", target),
            .threadgroup_position_in_grid => return self.vecBuiltinExpr("gl_WorkGroupID", target),
            .thread_position_in_threadgroup => return self.vecBuiltinExpr("gl_LocalInvocationID", target),
            .threads_per_threadgroup => return self.vecBuiltinExpr("gl_WorkGroupSize", target),
            .threadgroups_per_grid => return self.vecBuiltinExpr("gl_NumWorkGroups", target),
            .thread_index_in_threadgroup => return self.convertScalarExpr("gl_LocalInvocationIndex", "uint", target),
            .thread_index_in_simdgroup => return self.convertScalarExpr("gl_SubgroupInvocationID", "uint", target),
            .threads_per_simdgroup => return self.convertScalarExpr("gl_SubgroupSize", "uint", target),
            .simdgroup_index_in_threadgroup => return self.convertScalarExpr("gl_SubgroupID", "uint", target),
            else => return self.err(.{ .line = 1, .col = 1 }, "attribute [[{s}]] cannot be lowered to a GLSL input", .{@tagName(attr.kind)}),
        }
    }

    fn vecBuiltinExpr(self: *Gen, raw: []const u8, target: []const u8) ![]const u8 {
        if (std.mem.eql(u8, target, "uint")) return std.fmt.allocPrint(self.alloc, "{s}.x", .{raw});
        if (std.mem.eql(u8, target, "int")) return std.fmt.allocPrint(self.alloc, "int({s}.x)", .{raw});
        if (std.mem.startsWith(u8, target, "uvec2") or std.mem.startsWith(u8, target, "ivec2")) {
            if (std.mem.eql(u8, target, "uvec2")) return std.fmt.allocPrint(self.alloc, "{s}.xy", .{raw});
            return std.fmt.allocPrint(self.alloc, "{s}({s}.xy)", .{ target, raw });
        }
        if (std.mem.eql(u8, target, "uvec3")) return std.fmt.allocPrint(self.alloc, "{s}.xyz", .{raw});
        return std.fmt.allocPrint(self.alloc, "{s}({s})", .{ target, raw });
    }

    fn writeMain(self: *Gen, w: *Writer, entry: *const ast.FunctionDecl) anyerror!void {
        try w.writeAll("void main() {\n");
        var args: std.ArrayList([]const u8) = .empty;
        for (entry.params) |p| {
            if (isResourceParam(p)) continue;
            const pname = p.name orelse return self.err(p.loc, "entry parameter needs a name in GLSL output", .{});
            const rt = try self.resolveRType(&p.ty);
            if (findAttr(p.attrs, .stage_in) != null) {
                try w.writeAll("    ");
                try self.writeDecl(w, &p.ty, pname, p.arrayDims);
                try w.writeAll(";\n");
                const sd = self.structDeclFor(&p.ty) orelse return self.err(p.loc, "stage_in parameter must have a struct type", .{});
                const sname = self.sanitize(pname);
                for (sd.fields) |f| {
                    const fname = self.sanitize(f.name);
                    if (entry.stage == .vertex) {
                        try w.print("    {s}.{s} = _in_{s};\n", .{ sname, fname, self.sanitize(f.name) });
                    } else if (entry.stage == .fragment) {
                        const frt = try self.resolveRType(&f.ty);
                        if (findAttr(f.attrs, .position) != null) {
                            const expr = try self.fragCoordExpr(frt.gtype);
                            try w.print("    {s}.{s} = {s};\n", .{ sname, fname, expr });
                        } else if (findAttr(f.attrs, .front_facing) != null) {
                            const expr = try self.convertScalarExpr("gl_FrontFacing", "bool", frt.gtype);
                            try w.print("    {s}.{s} = {s};\n", .{ sname, fname, expr });
                        } else if (findAttr(f.attrs, .sample_id) != null) {
                            const expr = try self.convertScalarExpr("gl_SampleID", "int", frt.gtype);
                            try w.print("    {s}.{s} = {s};\n", .{ sname, fname, expr });
                        } else if (findAttr(f.attrs, .point_size) != null) {
                            return self.err(f.loc, "[[point_size]] input is not supported in GLSL output", .{});
                        } else {
                            try w.print("    {s}.{s} = _in_{s};\n", .{ sname, fname, self.sanitize(f.name) });
                        }
                    }
                }
                try args.append(self.alloc, sname);
            } else if (findAttr(p.attrs, .attribute)) |_| {
                const inName = try std.fmt.allocPrint(self.alloc, "_in_{s}", .{self.sanitize(pname)});
                try args.append(self.alloc, inName);
            } else if (firstBuiltinAttr(p.attrs)) |a| {
                try args.append(self.alloc, try self.builtinInputExpr(a, rt));
            } else {
                return self.err(p.loc, "entry parameter '{s}' has no GLSL lowering", .{pname});
            }
        }
        try w.writeAll("    ");
        const retRt = try self.resolveRType(&entry.retTy);
        const callee = self.entryFuncName(entry);
        if (entry.stage == .kernel or retRt.isVoid) {
            try w.print("{s}(", .{callee});
            for (args.items, 0..) |a, idx| {
                if (idx > 0) try w.writeAll(", ");
                try w.writeAll(a);
            }
            try w.writeAll(");\n");
        } else if (self.structDeclFor(&entry.retTy)) |sd| {
            try self.writeDecl(w, &entry.retTy, "_ret", &.{});
            try w.writeAll(" = ");
            try w.print("{s}(", .{callee});
            for (args.items, 0..) |a, idx| {
                if (idx > 0) try w.writeAll(", ");
                try w.writeAll(a);
            }
            try w.writeAll(");\n");
            if (entry.stage == .vertex) {
                for (sd.fields) |f| {
                    const fname = self.sanitize(f.name);
                    if (findAttr(f.attrs, .position) != null) {
                        const frt = try self.resolveRType(&f.ty);
                        if (std.mem.eql(u8, frt.gtype, "vec4")) {
                            try w.print("    gl_Position = _ret.{s};\n", .{fname});
                        } else {
                            try w.print("    gl_Position = vec4(_ret.{s});\n", .{fname});
                        }
                    } else if (findAttr(f.attrs, .point_size) != null) {
                        try w.print("    gl_PointSize = float(_ret.{s});\n", .{fname});
                    } else {
                        try w.print("    _out_{s} = _ret.{s};\n", .{ fname, fname });
                    }
                }
            } else {
                for (sd.fields) |f| {
                    const fname = self.sanitize(f.name);
                    if (findAttr(f.attrs, .depth) != null) {
                        try w.print("    gl_FragDepth = float(_ret.{s});\n", .{fname});
                    } else {
                        try w.print("    _out_{s} = _ret.{s};\n", .{ fname, fname });
                    }
                }
            }
        } else {
            if (entry.stage == .vertex) {
                try w.print("gl_Position = vec4({s}(", .{callee});
            } else {
                try w.print("_alloy_color = vec4({s}(", .{callee});
            }
            for (args.items, 0..) |a, idx| {
                if (idx > 0) try w.writeAll(", ");
                try w.writeAll(a);
            }
            try w.writeAll("));\n");
        }
        try w.writeAll("}\n");
    }

    fn fragCoordExpr(self: *Gen, target: []const u8) ![]const u8 {
        if (std.mem.eql(u8, target, "vec4")) return "gl_FragCoord";
        if (std.mem.eql(u8, target, "vec3")) return "gl_FragCoord.xyz";
        if (std.mem.eql(u8, target, "vec2")) return "gl_FragCoord.xy";
        return std.fmt.allocPrint(self.alloc, "{s}(gl_FragCoord)", .{target});
    }

    fn firstBuiltinAttr(attrs: []const types.AttrVal) ?types.AttrVal {
        for (attrs) |a| if (a.isBuiltinStageIn()) return a;
        return null;
    }

    fn writeStmt(self: *Gen, w: *Writer, s: *const ast.Stmt, depth: u32) anyerror!void {
        switch (s.*) {
            .block => |b| {
                if (depth > 0) try writeIndent(w, depth);
                try w.writeAll("{\n");
                try self.pushScope();
                for (b.stmts) |st| try self.writeStmt(w, st, depth + 1);
                self.popScope();
                try writeIndent(w, depth);
                try w.writeAll("}\n");
            },
            .varDecl => |decls| {
                var anyVisible = false;
                for (decls) |v| {
                    if (v.quals.space != .workgroup) anyVisible = true;
                }
                if (!anyVisible) return;
                try writeIndent(w, depth);
                try self.writeVarDecls(w, decls);
                try w.writeAll(";\n");
            },
            .expr => |ex| {
                try writeIndent(w, depth);
                try self.writeExprStmt(w, ex.e);
                try w.writeAll(";\n");
            },
            .ifStmt => |i| {
                try writeIndent(w, depth);
                try w.writeAll("if (");
                try self.writeExpr(w, i.cond, 1);
                try w.writeAll(") ");
                try self.writeInlineStmt(w, i.then, depth);
                if (i.else_) |el| {
                    try w.writeAll(" else ");
                    try self.writeInlineStmt(w, el, depth);
                }
                try w.writeByte('\n');
            },
            .whileStmt => |wh| {
                try writeIndent(w, depth);
                try w.writeAll("while (");
                try self.writeExpr(w, wh.cond, 1);
                try w.writeAll(") ");
                try self.writeInlineStmt(w, wh.body, depth);
                try w.writeByte('\n');
            },
            .doWhileStmt => |dw| {
                try writeIndent(w, depth);
                try w.writeAll("do ");
                try self.writeInlineStmt(w, dw.body, depth);
                try w.writeAll(" while (");
                try self.writeExpr(w, dw.cond, 1);
                try w.writeAll(");\n");
            },
            .forStmt => |f| {
                try writeIndent(w, depth);
                try w.writeAll("for (");
                try self.pushScope();
                if (f.init) |ini| {
                    switch (ini.*) {
                        .varDecl => |decls| try self.writeVarDecls(w, decls),
                        .expr => |ex| try self.writeExpr(w, ex.e, 1),
                        else => {},
                    }
                }
                try w.writeAll("; ");
                if (f.cond) |c| try self.writeExpr(w, c, 1);
                try w.writeAll("; ");
                if (f.step) |st| try self.writeExpr(w, st, 1);
                try w.writeAll(") ");
                try self.writeInlineStmt(w, f.body, depth);
                self.popScope();
                try w.writeByte('\n');
            },
            .switchStmt => |sw| {
                try writeIndent(w, depth);
                try w.writeAll("switch (");
                try self.writeExpr(w, sw.cond, 1);
                try w.writeAll(") ");
                try self.writeInlineStmt(w, sw.body, depth);
                try w.writeByte('\n');
            },
            .caseStmt => |cs| {
                try writeIndent(w, depth);
                if (cs.value) |v| {
                    try w.writeAll("case ");
                    try self.writeExpr(w, v, 1);
                    try w.writeAll(":\n");
                } else {
                    try w.writeAll("default:\n");
                }
            },
            .returnStmt => |r| {
                try writeIndent(w, depth);
                try w.writeAll("return");
                if (r.value) |v| {
                    try w.writeByte(' ');
                    try self.writeExpr(w, v, 1);
                }
                try w.writeAll(";\n");
            },
            .breakStmt => {
                try writeIndent(w, depth);
                try w.writeAll("break;\n");
            },
            .continueStmt => {
                try writeIndent(w, depth);
                try w.writeAll("continue;\n");
            },
            .staticAssert => {},
            .empty => {
                try writeIndent(w, depth);
                try w.writeAll(";\n");
            },
        }
    }

    fn writeInlineStmt(self: *Gen, w: *Writer, s: *const ast.Stmt, depth: u32) anyerror!void {
        switch (s.*) {
            .block => |b| {
                try w.writeAll("{\n");
                try self.pushScope();
                for (b.stmts) |st| try self.writeStmt(w, st, depth + 1);
                self.popScope();
                try writeIndent(w, depth);
                try w.writeByte('}');
            },
            .varDecl => |decls| {
                try self.writeVarDecls(w, decls);
                try w.writeByte(';');
            },
            .expr => |ex| {
                var is_barrier = false;
                if (ex.e.* == .call and ex.e.call.callee.* == .ident) {
                    is_barrier = std.mem.eql(u8, stripNamespace(ex.e.call.callee.ident.name), "threadgroup_barrier");
                }
                if (is_barrier) {
                    try w.writeAll("{ ");
                    try self.writeExprStmt(w, ex.e);
                    try w.writeAll("; }");
                } else {
                    try self.writeExpr(w, ex.e, 1);
                    try w.writeByte(';');
                }
            },
            .ifStmt => |i| {
                try w.writeAll("if (");
                try self.writeExpr(w, i.cond, 1);
                try w.writeAll(") ");
                try self.writeInlineStmt(w, i.then, depth);
                if (i.else_) |el| {
                    try w.writeAll(" else ");
                    try self.writeInlineStmt(w, el, depth);
                }
            },
            .whileStmt => |wh| {
                try w.writeAll("while (");
                try self.writeExpr(w, wh.cond, 1);
                try w.writeAll(") ");
                try self.writeInlineStmt(w, wh.body, depth);
            },
            .doWhileStmt => |dw| {
                try w.writeAll("do ");
                try self.writeInlineStmt(w, dw.body, depth);
                try w.writeAll(" while (");
                try self.writeExpr(w, dw.cond, 1);
                try w.writeAll(");");
            },
            .switchStmt => |sw| {
                try w.writeAll("switch (");
                try self.writeExpr(w, sw.cond, 1);
                try w.writeAll(") ");
                try self.writeInlineStmt(w, sw.body, depth);
            },
            .caseStmt => |cs| {
                if (cs.value) |v| {
                    try w.writeAll("case ");
                    try self.writeExpr(w, v, 1);
                    try w.writeAll(":");
                } else {
                    try w.writeAll("default:");
                }
            },
            .forStmt => |f| {
                try w.writeAll("for (");
                try self.pushScope();
                if (f.init) |ini| {
                    switch (ini.*) {
                        .varDecl => |decls| try self.writeVarDecls(w, decls),
                        .expr => |ex| try self.writeExpr(w, ex.e, 1),
                        else => {},
                    }
                }
                try w.writeAll("; ");
                if (f.cond) |c| try self.writeExpr(w, c, 1);
                try w.writeAll("; ");
                if (f.step) |st| try self.writeExpr(w, st, 1);
                try w.writeAll(") ");
                try self.writeInlineStmt(w, f.body, depth);
                self.popScope();
            },
            .returnStmt => |r| {
                try w.writeAll("return");
                if (r.value) |v| {
                    try w.writeByte(' ');
                    try self.writeExpr(w, v, 1);
                }
                try w.writeByte(';');
            },
            .breakStmt => try w.writeAll("break;"),
            .continueStmt => try w.writeAll("continue;"),
            .staticAssert => try w.writeByte(';'),
            .empty => try w.writeByte(';'),
        }
    }

    fn writeVarDecls(self: *Gen, w: *Writer, decls: []*ast.VarDecl) anyerror!void {
        var first = true;
        for (decls) |v| {
            if (v.quals.space == .workgroup) continue;
            if (first) {
                try self.writeVarDeclPrefix(w, v);
                first = false;
            } else {
                try w.writeAll(", ");
            }
            try w.writeAll(self.sanitize(v.name));
            var dims: std.ArrayList(u32) = .empty;
            try self.collectDims(&v.ty, &dims);
            for (v.arrayDims) |e| {
                const dv = try self.evalConstU32(e, e.getLoc(), "array size");
                try dims.append(self.alloc, dv);
            }
            for (dims.items) |d| try w.print("[{d}]", .{d});
            if (v.init) |ini| {
                try w.writeAll(" = ");
                try self.writeExpr(w, ini, 1);
            }
            const isAuto = std.mem.eql(u8, v.ty.base, "auto");
            var gtype: []const u8 = "";
            var rank: u32 = 0;
            if (isAuto) {
                if (v.init) |ini| {
                    const info = try self.exprInfo(ini);
                    gtype = info.gtype orelse return self.err(v.loc, "cannot infer type of 'auto' variable '{s}' in GLSL output", .{v.name});
                    rank = info.rank;
                } else {
                    return self.err(v.loc, "'auto' variable '{s}' needs an initializer", .{v.name});
                }
            } else {
                const rt = try self.resolveRType(&v.ty);
                gtype = rt.gtype;
                rank = rt.rank + @as(u32, @intCast(v.arrayDims.len));
            }
            try self.declare(v.name, .{ .kind = .value, .gtype = gtype, .rank = rank });
        }
    }

    fn writeVarDeclPrefix(self: *Gen, w: *Writer, v: *const ast.VarDecl) anyerror!void {
        if (std.mem.eql(u8, v.ty.base, "auto")) {
            const ini = v.init orelse return self.err(v.loc, "'auto' variable '{s}' needs an initializer", .{v.name});
            const info = try self.exprInfo(ini);
            const gtype = info.gtype orelse return self.err(v.loc, "cannot infer type of 'auto' variable '{s}' in GLSL output", .{v.name});
            if (v.quals.isConst) try w.writeAll("const ");
            try self.writeGType(w, gtype);
            try w.writeByte(' ');
            return;
        }
        const rt = try self.resolveRType(&v.ty);
        if (rt.ptr != 0 or rt.isRef) return self.err(v.loc, "pointer or reference variable '{s}' is not supported in GLSL output", .{v.name});
        if (rt.tex != null or rt.isSampler) return self.err(v.loc, "texture or sampler variable '{s}' is not supported in GLSL output", .{v.name});
        if (v.quals.isStatic) return self.err(v.loc, "static local variable '{s}' is not supported in GLSL output", .{v.name});
        if (v.quals.isConst or v.quals.isConstexpr) try w.writeAll("const ");
        try self.writeRTypeBase(w, rt);
        try w.writeByte(' ');
    }

    fn writeExprStmt(self: *Gen, w: *Writer, e: *const ast.Expr) anyerror!void {
        if (e.* == .call) {
            const c = e.call;
            if (c.callee.* == .ident) {
                const name = stripNamespace(c.callee.ident.name);
                if (std.mem.eql(u8, name, "threadgroup_barrier")) {
                    try self.writeThreadgroupBarrier(w, c.args);
                    return;
                }
                if (std.mem.eql(u8, name, "simdgroup_barrier")) {
                    try w.writeAll("subgroupBarrier()");
                    return;
                }
            }
        }
        try self.writeExpr(w, e, 1);
    }

    fn writeThreadgroupBarrier(self: *Gen, w: *Writer, args: []*ast.Expr) anyerror!void {
        var memDevice = false;
        var memTexture = false;
        if (args.len > 0) {
            const t = self.argText(args[0]);
            if (std.mem.indexOf(u8, t, "mem_device") != null) memDevice = true;
            if (std.mem.indexOf(u8, t, "mem_texture") != null) memTexture = true;
            if (std.mem.indexOf(u8, t, "mem_threadgroup") != null) try w.writeAll("memoryBarrierShared(); ");
        }
        if (memDevice) try w.writeAll("memoryBarrierBuffer(); ");
        if (memTexture) try w.writeAll("memoryBarrierImage(); ");
        try w.writeAll("barrier()");
    }

    fn argText(self: *Gen, e: *const ast.Expr) []const u8 {
        _ = self;
        return switch (e.*) {
            .ident => |id| id.name,
            else => "",
        };
    }

    fn writeIndent(w: *Writer, depth: u32) !void {
        var i: u32 = 0;
        while (i < depth) : (i += 1) try w.writeAll("    ");
    }

    fn vecPrefixOf(gtype: []const u8) ?[]const u8 {
        const prefixes = [_][]const u8{ "dvec", "ivec", "uvec", "bvec", "vec" };
        for (prefixes) |p| {
            if (std.mem.startsWith(u8, gtype, p) and gtype.len == p.len + 1) {
                const c = gtype[p.len];
                if (c >= '2' and c <= '4') return p;
            }
        }
        return null;
    }

    fn vecLenOf(gtype: []const u8) ?u32 {
        const p = vecPrefixOf(gtype) orelse return null;
        return @intCast(gtype[p.len] - '0');
    }

    fn vecScalarOf(gtype: []const u8) ?[]const u8 {
        const p = vecPrefixOf(gtype) orelse return null;
        if (std.mem.eql(u8, p, "vec")) return "float";
        if (std.mem.eql(u8, p, "ivec")) return "int";
        if (std.mem.eql(u8, p, "uvec")) return "uint";
        if (std.mem.eql(u8, p, "bvec")) return "bool";
        return "double";
    }

    fn prefixOfScalar(sc: []const u8) []const u8 {
        if (std.mem.eql(u8, sc, "bool")) return "bvec";
        if (std.mem.eql(u8, sc, "int")) return "ivec";
        if (std.mem.eql(u8, sc, "uint")) return "uvec";
        if (std.mem.eql(u8, sc, "double")) return "dvec";
        return "vec";
    }

    fn scalarRank(sc: []const u8) u8 {
        if (std.mem.eql(u8, sc, "double")) return 4;
        if (std.mem.eql(u8, sc, "float")) return 3;
        if (std.mem.eql(u8, sc, "uint")) return 2;
        if (std.mem.eql(u8, sc, "int")) return 1;
        return 0;
    }

    fn promoteScalar(a: []const u8, b: []const u8) []const u8 {
        return if (scalarRank(a) >= scalarRank(b)) a else b;
    }

    fn isMatGType(gtype: []const u8) bool {
        return std.mem.startsWith(u8, gtype, "mat") or std.mem.startsWith(u8, gtype, "dmat");
    }

    fn numericCompatible(a: []const u8, b: []const u8) bool {
        if (std.mem.eql(u8, a, b)) return true;
        const pa = vecPrefixOf(a);
        const pb = vecPrefixOf(b);
        if (pa != null and pb != null) return vecLenOf(a).? == vecLenOf(b).?;
        if (pa != null or pb != null) return false;
        const numeric = [_][]const u8{ "int", "uint", "float", "double", "bool" };
        for (numeric) |n| {
            if (std.mem.eql(u8, a, n)) {
                for (numeric) |m| if (std.mem.eql(u8, b, m)) return true;
                return false;
            }
        }
        return false;
    }

    fn promoteGType(self: *Gen, a_opt: ?[]const u8, b_opt: ?[]const u8) !?[]const u8 {
        const a = a_opt orelse return b_opt;
        const b = b_opt orelse return a_opt;
        if (std.mem.eql(u8, a, b)) return a;
        if (isMatGType(a)) return a;
        if (isMatGType(b)) return b;
        const pa = vecPrefixOf(a);
        const pb = vecPrefixOf(b);
        if (pa != null and pb != null) {
            const len = vecLenOf(a).?;
            const sa = vecScalarOf(a).?;
            const sb = vecScalarOf(b).?;
            return try std.fmt.allocPrint(self.alloc, "{s}{d}", .{ prefixOfScalar(promoteScalar(sa, sb)), len });
        }
        if (pa != null) {
            const len = vecLenOf(a).?;
            const sa = vecScalarOf(a).?;
            return try std.fmt.allocPrint(self.alloc, "{s}{d}", .{ prefixOfScalar(promoteScalar(sa, b)), len });
        }
        if (pb != null) {
            const len = vecLenOf(b).?;
            const sb = vecScalarOf(b).?;
            return try std.fmt.allocPrint(self.alloc, "{s}{d}", .{ prefixOfScalar(promoteScalar(a, sb)), len });
        }
        return promoteScalar(a, b);
    }

    fn isSwizzleName(name: []const u8) bool {
        if (name.len == 0 or name.len > 4) return false;
        for (name) |c| {
            if (std.mem.indexOfScalar(u8, "xyzwrgbastpq", c) == null) return false;
        }
        return true;
    }

    fn structFieldInfo(self: *Gen, structName: []const u8, fieldName: []const u8) anyerror!ExprInfo {
        const sd = self.structs.get(structName) orelse return .{};
        for (sd.fields) |f| {
            if (std.mem.eql(u8, f.name, fieldName)) {
                const rt = try self.resolveRType(&f.ty);
                return .{ .gtype = rt.gtype, .rank = rt.rank + @as(u32, @intCast(f.arrayDims.len)), .tex = rt.tex };
            }
        }
        return .{};
    }

    fn pointerElemGType(self: *Gen, e: *const ast.Expr) anyerror!?[]const u8 {
        switch (e.*) {
            .ident => |id| {
                if (self.lookup(id.name)) |s| {
                    if (s.kind == .buffer_array) return s.gtype;
                }
                const info = try self.exprInfo(e);
                if (info.ptrBuf) return info.gtype;
                return null;
            },
            .unary => |u| if (u.op == .addrOf) return (try self.exprInfo(u.operand)).gtype else return null,
            .binary => |b| if (b.op == .add or b.op == .sub) {
                const li = try self.exprInfo(b.lhs);
                if (li.ptrBuf) return li.gtype;
                if (b.op == .add) {
                    const ri = try self.exprInfo(b.rhs);
                    if (ri.ptrBuf) return ri.gtype;
                }
                return null;
            } else return null,
            else => return null,
        }
    }

    fn atomicTargetInfo(self: *Gen, e: *const ast.Expr) anyerror!ExprInfo {
        switch (e.*) {
            .unary => |u| if (u.op == .addrOf) return self.exprInfo(u.operand) else return .{},
            .ident => |id| {
                if (self.lookup(id.name)) |s| {
                    if (s.kind == .buffer_array) return .{ .gtype = s.gtype };
                }
                return self.exprInfo(e);
            },
            else => return self.exprInfo(e),
        }
    }

    fn ctorGType(self: *Gen, name: []const u8) anyerror!?[]const u8 {
        if (scalarFromBaseName(name)) |sc| {
            if (std.mem.eql(u8, sc, "void")) return null;
            return sc;
        }
        if (types.parseVecName(name)) |vn| {
            if (vn.scalar == .none) return null;
            return try std.fmt.allocPrint(self.alloc, "{s}{d}", .{ scalarPrefix(vn.scalar), vn.len });
        }
        if (types.parseMatName(name)) |mn| {
            const prefix = if (mn.scalar == .f64) "dmat" else "mat";
            return try std.fmt.allocPrint(self.alloc, "{s}{d}x{d}", .{ prefix, mn.cols, mn.rows });
        }
        if (self.structs.get(name) != null) return name;
        if (self.aliases.get(name)) |ad| {
            const rt = try self.resolveRType(ad);
            return rt.gtype;
        }
        if (self.enums.get(name)) |ed| {
            if (ed.underlying) |ut| {
                const urt = try self.resolveRType(&ut);
                if (std.mem.eql(u8, urt.gtype, "uint")) return "uint";
            }
            return "int";
        }
        return null;
    }

    fn boolShape(self: *Gen, info: ExprInfo) !ExprInfo {
        if (info.gtype) |g| {
            if (vecLenOf(g)) |len| {
                return .{ .gtype = try std.fmt.allocPrint(self.alloc, "bvec{d}", .{len}), .isBool = true };
            }
        }
        return .{ .gtype = "bool", .isBool = true };
    }

    fn exprInfo(self: *Gen, e: *const ast.Expr) anyerror!ExprInfo {
        switch (e.*) {
            .intLit => |lit| {
                const g = if (std.mem.endsWith(u8, lit.text, "u") or std.mem.endsWith(u8, lit.text, "U")) "uint" else "int";
                return .{ .gtype = g };
            },
            .floatLit => return .{ .gtype = "float" },
            .boolLit => return .{ .gtype = "bool", .isBool = true },
            .charLit => return .{ .gtype = "int" },
            .stringLit => return .{},
            .ident => |id| {
                if (self.lookup(id.name)) |s| {
                    if (s.tex) |ti| return .{ .gtype = texColorGType(ti), .tex = ti };
                    return .{ .gtype = s.gtype, .rank = s.rank, .ptrBuf = s.kind == .buffer_array, .isBool = if (s.gtype) |g| std.mem.eql(u8, g, "bool") else false };
                }
                if (self.enumConsts.contains(id.name) or self.enumBareNames.contains(id.name)) return .{ .gtype = "int" };
                return .{};
            },
            .unary => |u| {
                const info = try self.exprInfo(u.operand);
                switch (u.op) {
                    .deref => return .{ .gtype = info.gtype, .rank = info.rank },
                    .addrOf => return .{ .gtype = info.gtype, .rank = info.rank, .ptrBuf = true },
                    .logicalNot => {
                        if (info.gtype) |g| {
                            if (vecPrefixOf(g) != null) return .{ .gtype = g, .isBool = true };
                        }
                        return .{ .gtype = "bool", .isBool = true };
                    },
                    else => return info,
                }
            },
            .binary => |b| {
                const li = try self.exprInfo(b.lhs);
                const ri = try self.exprInfo(b.rhs);
                switch (b.op) {
                    .eq, .ne, .lt, .gt, .le, .ge => {
                        if (li.gtype) |g| if (vecLenOf(g) != null) return self.boolShape(li);
                        if (ri.gtype) |g| if (vecLenOf(g) != null) return self.boolShape(ri);
                        return .{ .gtype = "bool", .isBool = true };
                    },
                    .logicalAnd, .logicalOr => {
                        if (li.gtype != null and li.gtype.?.len > 0 and (li.gtype.?[0] == 'b' and vecPrefixOf(li.gtype.?) != null)) return li;
                        if (ri.gtype != null and ri.gtype.?.len > 0 and (ri.gtype.?[0] == 'b' and vecPrefixOf(ri.gtype.?) != null)) return ri;
                        return .{ .gtype = "bool", .isBool = true };
                    },
                    .add, .sub => {
                        if (li.ptrBuf) return li;
                        if (ri.ptrBuf) return ri;
                        return .{ .gtype = try self.promoteGType(li.gtype, ri.gtype), .isBool = li.isBool and ri.isBool };
                    },
                    .mul => {
                        if (li.gtype) |lg| {
                            if (isMatGType(lg) and lg.len >= 6) {
                                const is_double = std.mem.startsWith(u8, lg, "dmat");
                                if (ri.gtype) |rg| {
                                    if (vecLenOf(rg) != null) {
                                        const rows = if (is_double) lg[6] else lg[5];
                                        const prefix = if (is_double) "dvec" else "vec";
                                        return .{ .gtype = try std.fmt.allocPrint(self.alloc, "{s}{c}", .{ prefix, rows }) };
                                    }
                                }
                                return .{ .gtype = lg };
                            }
                        }
                        if (ri.gtype) |rg| {
                            if (isMatGType(rg) and rg.len >= 6) {
                                const is_double = std.mem.startsWith(u8, rg, "dmat");
                                if (li.gtype) |lg| {
                                    if (vecLenOf(lg) != null) {
                                        const cols = if (is_double) rg[4] else rg[3];
                                        const prefix = if (is_double) "dvec" else "vec";
                                        return .{ .gtype = try std.fmt.allocPrint(self.alloc, "{s}{c}", .{ prefix, cols }) };
                                    }
                                }
                                return .{ .gtype = rg };
                            }
                        }
                        return .{ .gtype = try self.promoteGType(li.gtype, ri.gtype), .isBool = li.isBool and ri.isBool };
                    },
                    else => return .{ .gtype = try self.promoteGType(li.gtype, ri.gtype), .isBool = li.isBool and ri.isBool },
                }
            },
            .assign => |a| return self.exprInfo(a.lhs),
            .ternary => |t| {
                const ti = try self.exprInfo(t.then);
                if (ti.gtype != null) return ti;
                return self.exprInfo(t.else_);
            },
            .cast => |c| {
                const rt = try self.resolveRType(&c.ty);
                return .{ .gtype = rt.gtype };
            },
            .sizeofType => return .{ .gtype = "int" },
            .index => |ix| {
                const base = try self.exprInfo(ix.base);
                if (base.ptrBuf) return .{ .gtype = base.gtype, .rank = base.rank };
                if (base.rank > 0) return .{ .gtype = base.gtype, .rank = base.rank - 1 };
                if (base.gtype) |g| {
                    if (vecPrefixOf(g) != null) return .{ .gtype = vecScalarOf(g), .isBool = std.mem.startsWith(u8, g, "bvec") };
                    if (std.mem.startsWith(u8, g, "dmat")) {
                        const row = g[5];
                        return .{ .gtype = try std.fmt.allocPrint(self.alloc, "dvec{c}", .{row}) };
                    }
                    if (std.mem.startsWith(u8, g, "mat")) {
                        const row = g[4];
                        return .{ .gtype = try std.fmt.allocPrint(self.alloc, "vec{c}", .{row}) };
                    }
                }
                return .{};
            },
            .member => |m| {
                if (m.is_arrow) {
                    const elemStruct = (try self.pointerElemGType(m.base)) orelse return .{};
                    return self.structFieldInfo(elemStruct, m.name);
                }
                const base = try self.exprInfo(m.base);
                const g = base.gtype orelse return .{};
                if (vecPrefixOf(g) != null) {
                    if (!isSwizzleName(m.name)) return .{};
                    const pre = vecPrefixOf(g).?;
                    if (m.name.len == 1) return .{ .gtype = vecScalarOf(g), .isBool = std.mem.eql(u8, pre, "bvec") };
                    return .{ .gtype = try std.fmt.allocPrint(self.alloc, "{s}{d}", .{ pre, m.name.len }), .isBool = std.mem.eql(u8, pre, "bvec") };
                }
                return self.structFieldInfo(g, m.name);
            },
            .call => |c| {
                if (c.callee.* == .member) {
                    const m = c.callee.member;
                    const base = try self.exprInfo(m.base);
                    if (base.tex) |ti| {
                        if (std.mem.eql(u8, m.name, "sample_compare")) {
                            return .{ .gtype = switch (ti.sample) {
                                .f16, .f32 => "float",
                                .i32 => "int",
                                .u32 => "uint",
                            }, .isBool = false };
                        }
                        if (isTexSampleMethod(m.name) or std.mem.eql(u8, m.name, "read") or std.mem.eql(u8, m.name, "gather") or std.mem.eql(u8, m.name, "gather_compare")) {
                            return .{ .gtype = texColorGType(ti) };
                        }
                        if (std.mem.eql(u8, m.name, "get_width") or std.mem.eql(u8, m.name, "get_height") or std.mem.eql(u8, m.name, "get_depth") or std.mem.eql(u8, m.name, "get_num_mip_levels") or std.mem.eql(u8, m.name, "get_array_size")) {
                            return .{ .gtype = "uint" };
                        }
                    }
                    return .{};
                }
                if (c.callee.* != .ident) return .{};
                const raw = c.callee.ident.name;
                if (try self.ctorGType(raw)) |g| return .{ .gtype = g };
                const name = stripNamespace(raw);
                if (self.funcsByName.get(name)) |list| {
                    var best: ?*const ast.FunctionDecl = null;
                    var bestScore: u32 = 0;
                    for (list.items) |f| {
                        if (f.params.len != c.args.len) continue;
                        var score: u32 = 1;
                        var ok = true;
                        for (f.params, c.args) |p, a| {
                            const pr = self.resolveRType(&p.ty) catch {
                                ok = false;
                                break;
                            };
                            const ai = try self.exprInfo(a);
                            if (pr.tex != null) {
                                if (ai.tex != null) score += 2 else {
                                    ok = false;
                                    break;
                                }
                            } else if (pr.isSampler) {
                                if (ai.gtype != null and std.mem.eql(u8, ai.gtype.?, "sampler")) score += 2 else {
                                    ok = false;
                                    break;
                                }
                            } else if (ai.gtype != null) {
                                if (std.mem.eql(u8, ai.gtype.?, pr.gtype)) {
                                    score += 2;
                                } else if (numericCompatible(ai.gtype.?, pr.gtype)) {
                                    score += 1;
                                } else {
                                    ok = false;
                                    break;
                                }
                            } else score += 1;
                        }
                        if (!ok) continue;
                        if (best == null or score > bestScore) {
                            best = f;
                            bestScore = score;
                        }
                    }
                    const chosen = best orelse list.items[0];
                    const rt = try self.resolveRType(&chosen.retTy);
                    return .{ .gtype = rt.gtype, .rank = rt.rank };
                }
                if (std.mem.eql(u8, name, "dot") or std.mem.eql(u8, name, "length") or std.mem.eql(u8, name, "distance") or std.mem.eql(u8, name, "determinant")) return .{ .gtype = "float" };
                if (std.mem.eql(u8, name, "all") or std.mem.eql(u8, name, "any") or std.mem.eql(u8, name, "simd_is_first") or std.mem.eql(u8, name, "simd_is_helper_thread") or std.mem.eql(u8, name, "simd_any") or std.mem.eql(u8, name, "simd_all")) return .{ .gtype = "bool", .isBool = true };
                if (std.mem.eql(u8, name, "simd_active_threads_mask")) return .{ .gtype = "uint" };
                if (std.mem.startsWith(u8, name, "atomic_")) {
                    if (std.mem.eql(u8, name, "atomic_store_explicit")) return .{};
                    if (std.mem.eql(u8, name, "atomic_compare_exchange_weak_explicit") or std.mem.eql(u8, name, "atomic_compare_exchange_strong_explicit")) return .{ .gtype = "bool", .isBool = true };
                    if (c.args.len > 0) {
                        const ti = try self.atomicTargetInfo(c.args[0]);
                        if (ti.gtype) |g| return .{ .gtype = g };
                    }
                    return .{ .gtype = "uint" };
                }
                if (std.mem.eql(u8, name, "isnan") or std.mem.eql(u8, name, "isinf") or std.mem.eql(u8, name, "isfinite")) {
                    if (c.args.len > 0) return self.boolShape(try self.exprInfo(c.args[0]));
                    return .{ .gtype = "bool", .isBool = true };
                }
                if (std.mem.eql(u8, name, "transpose")) {
                    if (c.args.len > 0) {
                        const ai = try self.exprInfo(c.args[0]);
                        if (ai.gtype) |g| {
                            if (std.mem.startsWith(u8, g, "dmat") and g.len >= 7) return .{ .gtype = try std.fmt.allocPrint(self.alloc, "dmat{c}x{c}", .{ g[6], g[5] }) };
                            if (std.mem.startsWith(u8, g, "mat") and g.len >= 6) return .{ .gtype = try std.fmt.allocPrint(self.alloc, "mat{c}x{c}", .{ g[5], g[4] }) };
                        }
                    }
                    return .{};
                }
                if (std.mem.eql(u8, name, "step")) {
                    if (c.args.len > 1) return self.exprInfo(c.args[1]);
                    return .{};
                }
                if (std.mem.eql(u8, name, "smoothstep")) {
                    if (c.args.len > 2) return self.exprInfo(c.args[2]);
                    return .{};
                }
                if (std.mem.eql(u8, name, "select") or std.mem.eql(u8, name, "clamp") or std.mem.eql(u8, name, "mix") or std.mem.eql(u8, name, "fma") or std.mem.eql(u8, name, "min") or std.mem.eql(u8, name, "max") or std.mem.eql(u8, name, "pow") or std.mem.eql(u8, name, "modf")) {
                    if (c.args.len > 0) return self.exprInfo(c.args[0]);
                    return .{};
                }
                if (c.args.len > 0) return self.exprInfo(c.args[0]);
                return .{};
            },
            else => return .{},
        }
    }

    fn isTexSampleMethod(method: []const u8) bool {
        return std.mem.eql(u8, method, "sample") or std.mem.eql(u8, method, "sample_bias") or std.mem.eql(u8, method, "sample_level") or
            std.mem.eql(u8, method, "sample_compare") or std.mem.eql(u8, method, "sample_grad");
    }

    fn exprPrec(e: *const ast.Expr) u8 {
        return switch (e.*) {
            .assign => 1,
            .ternary => 2,
            .binary => |b| switch (b.op) {
                .logicalOr => 3,
                .logicalAnd => 4,
                .bitOr => 5,
                .bitXor => 6,
                .bitAnd => 7,
                .eq, .ne => 8,
                .lt, .gt, .le, .ge => 9,
                .shl, .shr => 10,
                .add, .sub => 11,
                .mul, .div, .mod => 12,
            },
            .unary => |u| if (u.op == .postInc or u.op == .postDec) 15 else 13,
            .cast => 13,
            .call, .index, .member => 15,
            else => 16,
        };
    }

    fn writeIntLit(self: *Gen, w: *Writer, text: []const u8) !void {
        _ = self;
        var end = text.len;
        while (end > 0 and (text[end - 1] == 'l' or text[end - 1] == 'L')) end -= 1;
        try w.writeAll(text[0..end]);
    }

    fn writeFloatLit(self: *Gen, w: *Writer, text: []const u8) !void {
        _ = self;
        var end = text.len;
        while (end > 0 and (text[end - 1] == 'h' or text[end - 1] == 'H' or text[end - 1] == 'f' or text[end - 1] == 'F')) end -= 1;
        try w.writeAll(text[0..end]);
    }

    fn charLitValue(text: []const u8) i64 {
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

    fn writePointerLValue(self: *Gen, w: *Writer, e: *const ast.Expr) anyerror!void {
        if (e.* == .unary and e.unary.op == .addrOf) return self.writeExpr(w, e.unary.operand, 15);
        try self.writePointerAccess(w, e, null);
    }

    const PtrRoot = struct { buf: []const u8, base: ?[]const u8 };

    fn appendPtrPart(self: *Gen, parts: *std.ArrayList([]const u8), e: *const ast.Expr, negate: bool) anyerror!void {
        const t = try self.exprText(e);
        if (negate) {
            try parts.append(self.alloc, try std.fmt.allocPrint(self.alloc, "(-int({s}))", .{t}));
        } else {
            try parts.append(self.alloc, try std.fmt.allocPrint(self.alloc, "int({s})", .{t}));
        }
    }

    fn ptrRootOf(self: *Gen, e: *const ast.Expr, parts: *std.ArrayList([]const u8)) anyerror!?PtrRoot {
        switch (e.*) {
            .ident => |id| {
                if (self.lookup(id.name)) |s| {
                    if (s.kind == .buffer_array) {
                        return .{ .buf = s.buf_name orelse self.sanitize(id.name), .base = s.buf_base };
                    }
                }
                return null;
            },
            .binary => |b| {
                if (b.op == .add) {
                    if (try self.ptrRootOf(b.lhs, parts)) |root| {
                        try self.appendPtrPart(parts, b.rhs, false);
                        return root;
                    }
                    if (try self.ptrRootOf(b.rhs, parts)) |root| {
                        try self.appendPtrPart(parts, b.lhs, false);
                        return root;
                    }
                    return null;
                }
                if (b.op == .sub) {
                    if (try self.ptrRootOf(b.lhs, parts)) |root| {
                        try self.appendPtrPart(parts, b.rhs, true);
                        return root;
                    }
                    return null;
                }
                return null;
            },
            .unary => |u| {
                if (u.op == .addrOf) {
                    switch (u.operand.*) {
                        .index => |ix| {
                            const root = (try self.ptrRootOf(ix.base, parts)) orelse return null;
                            try self.appendPtrPart(parts, ix.idx, false);
                            return root;
                        },
                        else => return null,
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    fn writePointerAccess(self: *Gen, w: *Writer, ptr_expr: *const ast.Expr, idx: ?*const ast.Expr) anyerror!void {
        var parts: std.ArrayList([]const u8) = .empty;
        const root = (try self.ptrRootOf(ptr_expr, &parts)) orelse return self.err(ptr_expr.getLoc(), "pointer expression is not supported in GLSL output; use a buffer parameter, buffer plus offset, or address of a buffer element", .{});
        if (idx) |ie| try self.appendPtrPart(&parts, ie, false);
        try w.writeAll(root.buf);
        try w.writeByte('[');
        if (root.base) |b| {
            try w.writeAll(b);
            for (parts.items) |pt| {
                try w.writeAll(" + ");
                try w.writeAll(pt);
            }
        } else if (parts.items.len == 0) {
            try w.writeByte('0');
        } else {
            for (parts.items, 0..) |pt, i| {
                if (i > 0) try w.writeAll(" + ");
                try w.writeAll(pt);
            }
        }
        try w.writeByte(']');
    }

    fn writeIndexBase(self: *Gen, w: *Writer, base: *const ast.Expr) anyerror!void {
        if (base.* == .binary) {
            const b = base.binary;
            if (b.op == .add) {
                const li = try self.exprInfo(b.lhs);
                if (li.ptrBuf) {
                    try self.writeExpr(w, b.lhs, 15);
                    try w.writeByte('[');
                    try self.writeExpr(w, b.rhs, 1);
                    try w.writeByte(']');
                    return;
                }
                const ri = try self.exprInfo(b.rhs);
                if (ri.ptrBuf) {
                    try self.writeExpr(w, b.rhs, 15);
                    try w.writeByte('[');
                    try self.writeExpr(w, b.lhs, 1);
                    try w.writeByte(']');
                    return;
                }
            }
            if (b.op == .sub) {
                const li = try self.exprInfo(b.lhs);
                if (li.ptrBuf) {
                    const neg = try std.fmt.allocPrint(self.alloc, "-({s})", .{try self.exprText(b.rhs)});
                    try self.writeExpr(w, b.lhs, 15);
                    try w.writeByte('[');
                    try w.writeAll(neg);
                    try w.writeByte(']');
                    return;
                }
            }
        }
        try self.writeExpr(w, base, 15);
    }

    fn exprText(self: *Gen, e: *const ast.Expr) anyerror![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        try self.writeExpr(&aw.writer, e, 1);
        var list = aw.toArrayList();
        return list.toOwnedSlice(self.alloc);
    }

    fn writeArrow(self: *Gen, w: *Writer, base: *const ast.Expr, field: []const u8) anyerror!void {
        try self.writePointerAccess(w, base, null);
        try w.writeByte('.');
        try w.writeAll(self.sanitize(field));
    }

    fn writeBoolVecBinary(self: *Gen, w: *Writer, op: ast.BinaryOp, lhs: *const ast.Expr, rhs: *const ast.Expr, info: ExprInfo, minPrec: u8) anyerror!void {
        const g = info.gtype orelse return self.err(lhs.getLoc(), "invalid boolean vector operation", .{});
        const len = vecLenOf(g) orelse return self.err(lhs.getLoc(), "invalid boolean vector type", .{});
        const comps = "xyzw";
        try w.print("bvec{d}(", .{len});
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            if (i > 0) try w.writeAll(", ");
            const c = comps[i];
            const lop: []const u8 = switch (op) {
                .bitAnd, .logicalAnd => "&&",
                .bitOr, .logicalOr => "||",
                .bitXor => "!=",
                else => "&&",
            };
            try self.writeExpr(w, lhs, 15);
            try w.print(".{c} {s} ", .{c, lop});
            try self.writeExpr(w, rhs, 15);
            try w.print(".{c}", .{c});
        }
        try w.writeByte(')');
        _ = minPrec;
    }

    fn writeExpr(self: *Gen, w: *Writer, e: *const ast.Expr, minPrec: u8) anyerror!void {
        const prec = exprPrec(e);
        const parens = prec < minPrec;
        if (parens) try w.writeByte('(');
        switch (e.*) {
            .intLit => |lit| try self.writeIntLit(w, lit.text),
            .floatLit => |lit| try self.writeFloatLit(w, lit.text),
            .boolLit => |lit| try w.writeAll(if (lit.value) "true" else "false"),
            .stringLit => |lit| return self.err(lit.loc, "string literals are not supported in GLSL output", .{}),
            .charLit => |lit| try w.print("{d}", .{charLitValue(lit.text)}),
            .ident => |id| {
                if (self.lookup(id.name) == null) {
                    if (self.enumBareNames.get(id.name)) |qual| {
                        try w.writeAll(self.sanitize(qual));
                    } else {
                        try w.writeAll(self.sanitize(id.name));
                    }
                } else {
                    try w.writeAll(self.sanitize(id.name));
                }
            },
            .unary => |u| {
                switch (u.op) {
                    .postInc, .postDec => {
                        try self.writeExpr(w, u.operand, 15);
                        try w.writeAll(u.op.text());
                    },
                    .deref => try self.writePointerLValue(w, u.operand),
                    .addrOf => return self.err(u.loc, "address-of expressions are not supported in GLSL output", .{}),
                    .logicalNot => {
                        const oi = try self.exprInfo(u.operand);
                        if (oi.gtype) |g| {
                            if (vecPrefixOf(g) != null and std.mem.startsWith(u8, g, "bvec")) {
                                try w.writeAll("not(");
                                try self.writeExpr(w, u.operand, 1);
                                try w.writeByte(')');
                            } else {
                                try w.writeByte('!');
                                try self.writeExpr(w, u.operand, 14);
                            }
                        } else {
                            try w.writeByte('!');
                            try self.writeExpr(w, u.operand, 14);
                        }
                    },
                    else => {
                        try w.writeAll(u.op.text());
                        try self.writeExpr(w, u.operand, 14);
                    },
                }
            },
            .binary => |b| {
                const li = try self.exprInfo(b.lhs);
                const ri = try self.exprInfo(b.rhs);
                if ((b.op == .add or b.op == .sub) and (li.ptrBuf or ri.ptrBuf)) {
                    return self.err(b.loc, "pointer arithmetic is not supported in GLSL output; index the buffer directly", .{});
                }
                var handled = false;
                const isCmp = b.op == .eq or b.op == .ne or b.op == .lt or b.op == .gt or b.op == .le or b.op == .ge;
                const lv = if (li.gtype) |g| vecPrefixOf(g) != null else false;
                const rv = if (ri.gtype) |g| vecPrefixOf(g) != null else false;
                if (isCmp and (lv or rv)) {
                    const vt = if (lv) li.gtype.? else ri.gtype.?;
                    const fname: []const u8 = switch (b.op) {
                        .eq => "equal",
                        .ne => "notEqual",
                        .lt => "lessThan",
                        .gt => "greaterThan",
                        .le => "lessThanEqual",
                        .ge => "greaterThanEqual",
                        else => unreachable,
                    };
                    try w.writeAll(fname);
                    try w.writeByte('(');
                    if (li.gtype != null and std.mem.eql(u8, li.gtype.?, vt)) {
                        try self.writeExpr(w, b.lhs, 1);
                    } else {
                        try w.writeAll(vt);
                        try w.writeByte('(');
                        try self.writeExpr(w, b.lhs, 1);
                        try w.writeByte(')');
                    }
                    try w.writeAll(", ");
                    if (ri.gtype != null and std.mem.eql(u8, ri.gtype.?, vt)) {
                        try self.writeExpr(w, b.rhs, 1);
                    } else {
                        try w.writeAll(vt);
                        try w.writeByte('(');
                        try self.writeExpr(w, b.rhs, 1);
                        try w.writeByte(')');
                    }
                    try w.writeByte(')');
                    handled = true;
                }
                if (!handled) {
                    var boolVec = false;
                    if (li.gtype) |g| {
                        if (vecPrefixOf(g) != null and std.mem.startsWith(u8, g, "bvec")) boolVec = true;
                    }
                    if (ri.gtype) |g| {
                        if (vecPrefixOf(g) != null and std.mem.startsWith(u8, g, "bvec")) boolVec = true;
                    }
                    if (boolVec and (b.op == .bitAnd or b.op == .bitOr or b.op == .bitXor or b.op == .logicalAnd or b.op == .logicalOr)) {
                        const info = if (li.gtype != null and vecPrefixOf(li.gtype.?) != null) li else ri;
                        try self.writeBoolVecBinary(w, b.op, b.lhs, b.rhs, info, minPrec);
                    } else {
                        try self.writeExpr(w, b.lhs, prec);
                        try w.print(" {s} ", .{b.op.text()});
                        try self.writeExpr(w, b.rhs, prec + 1);
                    }
                }
            },
            .assign => |a| {
                try self.writeExpr(w, a.lhs, 2);
                try w.print(" {s} ", .{a.op.text()});
                try self.writeExpr(w, a.rhs, 1);
            },
            .ternary => |t| {
                try self.writeExpr(w, t.cond, 3);
                try w.writeAll(" ? ");
                try self.writeExpr(w, t.then, 2);
                try w.writeAll(" : ");
                try self.writeExpr(w, t.else_, 2);
            },
            .call => |c| {
                if (c.callee.* == .member) {
                    const m = c.callee.member;
                    try self.writeTextureCall(w, m.base, m.name, c.args, c.loc);
                } else if (c.callee.* == .ident) {
                    const raw = c.callee.ident.name;
                    if (self.ptr_calls.get(e)) |cs| {
                        const spec = &self.ptr_specs.items[cs.spec_index];
                        try w.writeAll(spec.name);
                        try w.writeByte('(');
                        var first = true;
                        for (spec.func.params, 0..) |p, idx| {
                            if (!first) try w.writeAll(", ");
                            if (p.ty.ptrDepth > 0) {
                                try w.writeAll(cs.bases[idx]);
                            } else {
                                try self.writeExpr(w, c.args[idx], 1);
                            }
                            first = false;
                        }
                        try w.writeByte(')');
                    } else if (try self.ctorGType(raw)) |g| {
                        try self.writeGType(w, g);
                        try w.writeByte('(');
                        for (c.args, 0..) |a, idx| {
                            if (idx > 0) try w.writeAll(", ");
                            try self.writeExpr(w, a, 1);
                        }
                        try w.writeByte(')');
                    } else {
                        const name = stripNamespace(raw);
                        if (self.funcsByName.contains(name)) {
                            try w.writeAll(self.sanitize(name));
                            try w.writeByte('(');
                            for (c.args, 0..) |a, idx| {
                                if (idx > 0) try w.writeAll(", ");
                                try self.writeExpr(w, a, 1);
                            }
                            try w.writeByte(')');
                        } else {
                            try self.writeBuiltinCall(w, name, c.args, c.loc);
                        }
                    }
                } else {
                    return self.err(c.loc, "indirect calls are not supported in GLSL output", .{});
                }
            },
            .index => |ix| {
                const bi = try self.exprInfo(ix.base);
                if (bi.ptrBuf) {
                    try self.writePointerAccess(w, ix.base, ix.idx);
                } else {
                    try self.writeIndexBase(w, ix.base);
                    try w.writeByte('[');
                    try self.writeExpr(w, ix.idx, 1);
                    try w.writeByte(']');
                }
            },
            .member => |m| {
                if (m.is_arrow) {
                    try self.writeArrow(w, m.base, m.name);
                } else {
                    try self.writeExpr(w, m.base, 15);
                    try w.writeByte('.');
                    try w.writeAll(self.sanitize(m.name));
                }
            },
            .cast => |c| {
                if (c.is_bitcast) {
                    try self.writeBitcast(w, &c.ty, c.operand, c.loc);
                } else {
                    const rt = try self.resolveRType(&c.ty);
                    if (rt.isVoid) return self.err(c.loc, "cannot cast to void in GLSL output", .{});
                    if (rt.structName != null) {
                        try self.writeExpr(w, c.operand, 13);
                    } else {
                        try self.writeRTypeBase(w, rt);
                        try w.writeByte('(');
                        try self.writeExpr(w, c.operand, 1);
                        try w.writeByte(')');
                    }
                }
            },
            .sizeofType => |st| {
                const lay = try self.typeLayout(&st.ty);
                try w.print("{d}", .{lay.size});
            },
            .initList => |il| {
                try w.writeAll("{ ");
                for (il.elems, 0..) |el, idx| {
                    if (idx > 0) try w.writeAll(", ");
                    try self.writeExpr(w, el, 1);
                }
                try w.writeAll(" }");
            },
        }
        if (parens) try w.writeByte(')');
    }

    fn writeArgs(self: *Gen, w: *Writer, args: []*ast.Expr, start: usize) anyerror!void {
        var i = start;
        while (i < args.len) : (i += 1) {
            if (i > start) try w.writeAll(", ");
            try self.writeExpr(w, args[i], 1);
        }
    }

    fn writeSplat(self: *Gen, w: *Writer, gtype: ?[]const u8, text: []const u8) !void {
        _ = self;
        if (gtype) |g| {
            if (vecPrefixOf(g) != null) {
                try w.print("{s}({s})", .{ g, text });
                return;
            }
        }
        try w.writeAll(text);
    }

    fn writeBuiltinCall(self: *Gen, w: *Writer, name: []const u8, args: []*ast.Expr, loc: diag.Loc) anyerror!void {
        if (std.mem.eql(u8, name, "discard_fragment")) {
            try w.writeAll("discard");
            return;
        }
        if (std.mem.eql(u8, name, "threadgroup_barrier")) {
            try self.writeThreadgroupBarrier(w, args);
            return;
        }
        if (std.mem.eql(u8, name, "simdgroup_barrier")) {
            try w.writeAll("subgroupBarrier()");
            return;
        }
        if (std.mem.startsWith(u8, name, "atomic_")) {
            return self.writeAtomicCall(w, name, args, loc);
        }
        if (std.mem.startsWith(u8, name, "simd_")) {
            return self.writeSimdCall(w, name, args, loc);
        }
        if (std.mem.eql(u8, name, "saturate")) {
            try w.writeAll("clamp(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(", 0.0, 1.0)");
            return;
        }
        if (std.mem.eql(u8, name, "frac")) {
            try w.writeAll("fract(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "dfdx")) {
            try w.writeAll("dFdx(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "dfdy")) {
            try w.writeAll("dFdy(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "fabs")) {
            try w.writeAll("abs(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "rsqrt")) {
            try w.writeAll("inversesqrt(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "atan2")) {
            try w.writeAll("atan(");
            try self.writeArgs(w, args, 0);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "powr")) {
            try w.writeAll("pow(");
            try self.writeArgs(w, args, 0);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "fmin") or std.mem.eql(u8, name, "fmax")) {
            try w.writeAll(if (std.mem.eql(u8, name, "fmin")) "min(" else "max(");
            try self.writeArgs(w, args, 0);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "copysign")) {
            try w.writeAll("uintBitsToFloat((floatBitsToUint(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(") & 0x7fffffffu) | (floatBitsToUint(");
            try self.writeExpr(w, args[1], 1);
            try w.writeAll(") & 0x80000000u))");
            return;
        }
        if (std.mem.eql(u8, name, "exp10")) {
            const ai = try self.exprInfo(args[0]);
            try w.writeAll("pow(");
            try self.writeSplat(w, ai.gtype, "10.0");
            try w.writeAll(", ");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "log1p")) {
            try w.writeAll("log(1.0 + ");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "cbrt")) {
            const ai = try self.exprInfo(args[0]);
            try w.writeAll("sign(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(") * pow(abs(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll("), ");
            try self.writeSplat(w, ai.gtype, "0.3333333333333333");
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "rint") or std.mem.eql(u8, name, "nearbyint")) {
            try w.writeAll("roundEven(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "lrint") or std.mem.eql(u8, name, "lround")) {
            try w.writeAll("round(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "fmod")) {
            try w.writeAll("(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(" - trunc(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(" / ");
            try self.writeExpr(w, args[1], 1);
            try w.writeAll(") * ");
            try self.writeExpr(w, args[1], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "remainder")) {
            try w.writeAll("(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(" - roundEven(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(" / ");
            try self.writeExpr(w, args[1], 1);
            try w.writeAll(") * ");
            try self.writeExpr(w, args[1], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "hypot")) {
            try w.writeAll("sqrt(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(" * ");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(" + ");
            try self.writeExpr(w, args[1], 1);
            try w.writeAll(" * ");
            try self.writeExpr(w, args[1], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "absdiff")) {
            try w.writeAll("abs(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(" - ");
            try self.writeExpr(w, args[1], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "rotate")) {
            try w.writeAll("(((");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(") << ((");
            try self.writeExpr(w, args[1], 1);
            try w.writeAll(") & 31)) | ((");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(") >> ((32 - ((");
            try self.writeExpr(w, args[1], 1);
            try w.writeAll(") & 31)) & 31)))");
            return;
        }
        if (std.mem.eql(u8, name, "all") or std.mem.eql(u8, name, "any")) {
            const ai = try self.exprInfo(args[0]);
            const isAll = std.mem.eql(u8, name, "all");
            if (ai.gtype) |g| {
                if (vecPrefixOf(g) != null and !std.mem.startsWith(u8, g, "bvec")) {
                    const len = vecLenOf(g).?;
                    if (isAll) try w.writeAll("all(") else try w.writeAll("any(");
                    try w.writeAll("notEqual(");
                    try self.writeExpr(w, args[0], 1);
                    try w.print(", {s}{d}(0)))", .{ g, len });
                    return;
                }
                if (std.mem.eql(u8, g, "int") or std.mem.eql(u8, g, "uint")) {
                    try w.writeByte('(');
                    try self.writeExpr(w, args[0], 1);
                    try w.writeAll(" != 0)");
                    return;
                }
            }
            if (isAll) try w.writeAll("all(") else try w.writeAll("any(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "select")) {
            const ci = try self.exprInfo(args[2]);
            const scalarBool = if (ci.gtype) |g| std.mem.eql(u8, g, "bool") else false;
            if (scalarBool) {
                try w.writeByte('(');
                try self.writeExpr(w, args[2], 1);
                try w.writeAll(" ? ");
                try self.writeExpr(w, args[1], 2);
                try w.writeAll(" : ");
                try self.writeExpr(w, args[0], 2);
                try w.writeByte(')');
            } else {
                try w.writeAll("mix(");
                try self.writeArgs(w, args, 0);
                try w.writeByte(')');
            }
            return;
        }
        if (std.mem.eql(u8, name, "isfinite")) {
            const ai = try self.exprInfo(args[0]);
            var is_vec = false;
            if (ai.gtype) |g| is_vec = vecPrefixOf(g) != null;
            if (is_vec) {
                try w.writeAll("equal(not(isnan(");
                try self.writeExpr(w, args[0], 1);
                try w.writeAll(")), not(isinf(");
                try self.writeExpr(w, args[0], 1);
                try w.writeAll(")))");
            } else {
                try w.writeAll("(!isnan(");
                try self.writeExpr(w, args[0], 1);
                try w.writeAll(") && !isinf(");
                try self.writeExpr(w, args[0], 1);
                try w.writeAll("))");
            }
            return;
        }
        if (std.mem.eql(u8, name, "popcount")) {
            try w.writeAll("bitCount(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "clz")) {
            try w.writeAll("(31 - findMSB(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll("))");
            return;
        }
        if (std.mem.eql(u8, name, "ctz")) {
            const ai = try self.exprInfo(args[0]);
            if (ai.gtype) |g| if (vecPrefixOf(g) != null) return self.err(loc, "ctz on integer vectors is not supported in GLSL output", .{});
            try w.writeAll("((");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll(" == 0) ? 32 : findLSB(");
            try self.writeExpr(w, args[0], 1);
            try w.writeAll("))");
            return;
        }
        if (std.mem.eql(u8, name, "reverse_bits")) {
            try w.writeAll("bitfieldReverse(");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "addsat") or std.mem.eql(u8, name, "subsat")) {
            try w.writeAll(if (std.mem.eql(u8, name, "addsat")) "alloyAddSat(" else "alloySubSat(");
            try self.writeArgs(w, args, 0);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, name, "erf") or std.mem.eql(u8, name, "erfc")) {
            try w.writeAll(if (std.mem.eql(u8, name, "erf")) "alloyErf(" else "alloyErfc(");
            try self.writeArgs(w, args, 0);
            try w.writeByte(')');
            return;
        }
        const unsupported = [_][]const u8{ "tgamma", "lgamma", "nextafter" };
        for (unsupported) |u| {
            if (std.mem.eql(u8, name, u)) return self.err(loc, "builtin '{s}' has no GLSL 450 equivalent", .{name});
        }
        const direct = [_][]const u8{
            "abs", "sign", "floor", "ceil", "trunc", "round", "fract", "sqrt", "exp", "exp2", "log", "log2", "log10",
            "sin", "cos", "tan", "asin", "acos", "atan", "sinh", "cosh", "tanh", "asinh", "acosh", "atanh", "pow", "mod", "min", "max", "clamp",
            "mix", "smoothstep", "step", "fma", "modf", "ldexp", "normalize", "length", "distance", "dot", "cross", "reflect",
            "refract", "faceforward", "transpose", "determinant", "inverse", "fwidth", "isnan", "isinf",
        };
        for (direct) |d| {
            if (std.mem.eql(u8, name, d)) {
                try w.writeAll(d);
                try w.writeByte('(');
                try self.writeArgs(w, args, 0);
                try w.writeByte(')');
                return;
            }
        }
        return self.err(loc, "builtin '{s}' has no GLSL 450 lowering", .{name});
    }

    fn writeSimdCall(self: *Gen, w: *Writer, name: []const u8, args: []*ast.Expr, loc: diag.Loc) anyerror!void {
        const map = [_]struct { n: []const u8, g: []const u8 }{
            .{ .n = "simd_sum", .g = "subgroupAdd" },
            .{ .n = "simd_product", .g = "subgroupMul" },
            .{ .n = "simd_min", .g = "subgroupMin" },
            .{ .n = "simd_max", .g = "subgroupMax" },
            .{ .n = "simd_prefix_exclusive_sum", .g = "subgroupExclusiveAdd" },
            .{ .n = "simd_prefix_inclusive_sum", .g = "subgroupInclusiveAdd" },
            .{ .n = "simd_shuffle", .g = "subgroupShuffle" },
            .{ .n = "simd_shuffle_xor", .g = "subgroupShuffleXor" },
            .{ .n = "simd_shuffle_up", .g = "subgroupShuffleUp" },
            .{ .n = "simd_shuffle_down", .g = "subgroupShuffleDown" },
            .{ .n = "simd_broadcast", .g = "subgroupBroadcast" },
            .{ .n = "simd_any", .g = "subgroupAny" },
            .{ .n = "simd_all", .g = "subgroupAll" },
        };
        for (map) |e| {
            if (std.mem.eql(u8, name, e.n)) {
                try w.writeAll(e.g);
                try w.writeByte('(');
                try self.writeArgs(w, args, 0);
                try w.writeByte(')');
                return;
            }
        }
        if (std.mem.eql(u8, name, "simd_is_first")) {
            try w.writeAll("(gl_SubgroupInvocationID == 0u)");
            return;
        }
        if (std.mem.eql(u8, name, "simd_is_helper_thread")) {
            try w.writeAll("false");
            return;
        }
        if (std.mem.eql(u8, name, "simd_active_threads_mask")) {
            try w.writeAll("subgroupBallot(true).x");
            return;
        }
        return self.err(loc, "builtin '{s}' has no GLSL 450 lowering", .{name});
    }

    fn writeAtomicLValue(self: *Gen, w: *Writer, e: *const ast.Expr) anyerror!void {
        switch (e.*) {
            .unary => |u| if (u.op == .addrOf) {
                switch (u.operand.*) {
                    .index => |ix| {
                        const bi = try self.exprInfo(ix.base);
                        if (bi.ptrBuf) {
                            try self.writePointerAccess(w, ix.base, ix.idx);
                        } else {
                            try self.writeExpr(w, u.operand, 15);
                        }
                        return;
                    },
                    else => return self.writeExpr(w, u.operand, 15),
                }
            },
            .ident => |id| {
                if (self.lookup(id.name)) |s| {
                    if (s.kind == .buffer_array) {
                        try self.writePointerAccess(w, e, null);
                        return;
                    }
                    if (s.kind == .value and s.rank == 0 and s.gtype != null) {
                        if (std.mem.eql(u8, s.gtype.?, "uint") or std.mem.eql(u8, s.gtype.?, "int")) {
                            try self.writeExpr(w, e, 15);
                            return;
                        }
                    }
                }
                return self.err(id.loc, "atomic target must be a buffer element in GLSL output", .{});
            },
            .binary => |b| {
                if (b.op == .add or b.op == .sub) {
                    try self.writePointerAccess(w, e, null);
                    return;
                }
                return self.writeExpr(w, e, 15);
            },
            else => return self.writeExpr(w, e, 15),
        }
    }

    fn writeTypedValue(self: *Gen, w: *Writer, gtype: []const u8, e: *const ast.Expr) anyerror!void {
        if (std.mem.eql(u8, gtype, "uint") or std.mem.eql(u8, gtype, "int")) {
            try w.print("{s}(", .{gtype});
            try self.writeExpr(w, e, 1);
            try w.writeByte(')');
        } else {
            try self.writeExpr(w, e, 1);
        }
    }

    fn writeAtomicCall(self: *Gen, w: *Writer, name: []const u8, args: []*ast.Expr, loc: diag.Loc) anyerror!void {
        if (std.mem.indexOf(u8, name, "compare_exchange") != null) {
            if (args.len < 3) return self.err(loc, "atomic compare exchange needs target, expected pointer and desired value", .{});
            const expectedExpr = switch (args[1].*) {
                .unary => |u| if (u.op == .addrOf) u.operand else return self.err(args[1].getLoc(), "atomic compare exchange expects the address of a local variable", .{}),
                else => return self.err(args[1].getLoc(), "atomic compare exchange expects the address of a local variable", .{}),
            };
            const ti = try self.atomicTargetInfo(args[0]);
            const gtype = ti.gtype orelse "uint";
            try w.writeAll("alloyAtomicCAS(atomicCompSwap(");
            try self.writeAtomicLValue(w, args[0]);
            try w.writeAll(", ");
            try self.writeExpr(w, expectedExpr, 1);
            try w.writeAll(", ");
            try self.writeTypedValue(w, gtype, args[2]);
            try w.writeAll("), ");
            try self.writeExpr(w, expectedExpr, 1);
            try w.writeByte(')');
            return;
        }
        if (args.len < 1) return self.err(loc, "atomic builtin needs a pointer argument", .{});
        const ti = try self.atomicTargetInfo(args[0]);
        const gtype = ti.gtype orelse "uint";
        var op = name;
        if (std.mem.startsWith(u8, op, "atomic_fetch_")) op = op["atomic_fetch_".len..] else if (std.mem.startsWith(u8, op, "atomic_")) op = op["atomic_".len..];
        if (std.mem.endsWith(u8, op, "_explicit")) op = op[0 .. op.len - "_explicit".len];
        if (std.mem.eql(u8, op, "load")) {
            try w.writeAll("atomicOr(");
            try self.writeAtomicLValue(w, args[0]);
            if (std.mem.eql(u8, gtype, "uint")) try w.writeAll(", 0u)") else try w.writeAll(", 0)");
            return;
        }
        if (args.len < 2) return self.err(loc, "atomic builtin needs a value argument", .{});
        if (std.mem.eql(u8, op, "store")) {
            try w.writeAll("atomicExchange(");
            try self.writeAtomicLValue(w, args[0]);
            try w.writeAll(", ");
            try self.writeTypedValue(w, gtype, args[1]);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, op, "sub")) {
            try w.writeAll("atomicAdd(");
            try self.writeAtomicLValue(w, args[0]);
            try w.writeAll(", ");
            if (std.mem.eql(u8, gtype, "uint")) {
                try w.writeAll("0u - ");
                try self.writeTypedValue(w, gtype, args[1]);
            } else {
                try w.writeByte('-');
                try self.writeTypedValue(w, gtype, args[1]);
            }
            try w.writeByte(')');
            return;
        }
        const glName: []const u8 = if (std.mem.eql(u8, op, "add")) "atomicAdd" else if (std.mem.eql(u8, op, "and")) "atomicAnd" else if (std.mem.eql(u8, op, "or")) "atomicOr" else if (std.mem.eql(u8, op, "xor")) "atomicXor" else if (std.mem.eql(u8, op, "min")) "atomicMin" else if (std.mem.eql(u8, op, "max")) "atomicMax" else if (std.mem.eql(u8, op, "exchange")) "atomicExchange" else return self.err(loc, "atomic builtin '{s}' has no GLSL 450 lowering", .{name});
        try w.writeAll(glName);
        try w.writeByte('(');
        try self.writeAtomicLValue(w, args[0]);
        try w.writeAll(", ");
        try self.writeTypedValue(w, gtype, args[1]);
        try w.writeByte(')');
    }

    fn writeBitcast(self: *Gen, w: *Writer, tr: *const ast.TypeRef, operand: *const ast.Expr, loc: diag.Loc) anyerror!void {
        const rt = try self.resolveRType(tr);
        const si = try self.exprInfo(operand);
        const src = si.gtype orelse return self.err(loc, "cannot infer source type of as_type in GLSL output", .{});
        const dst = rt.gtype;
        const cat = struct {
            fn of(g: []const u8) []const u8 {
                if (std.mem.startsWith(u8, g, "vec") or std.mem.eql(u8, g, "float") or std.mem.startsWith(u8, g, "dvec") or std.mem.eql(u8, g, "double")) return "float";
                if (std.mem.startsWith(u8, g, "uvec") or std.mem.eql(u8, g, "uint")) return "uint";
                if (std.mem.startsWith(u8, g, "ivec") or std.mem.eql(u8, g, "int")) return "int";
                if (std.mem.startsWith(u8, g, "bvec") or std.mem.eql(u8, g, "bool")) return "bool";
                return "other";
            }
        };
        const sc = cat.of(src);
        const dc = cat.of(dst);
        if (std.mem.eql(u8, src, dst)) {
            try self.writeExpr(w, operand, 1);
            return;
        }
        if (std.mem.eql(u8, dc, "uint") and std.mem.eql(u8, sc, "float")) {
            try w.writeAll("floatBitsToUint(");
            try self.writeExpr(w, operand, 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, dc, "int") and std.mem.eql(u8, sc, "float")) {
            try w.writeAll("floatBitsToInt(");
            try self.writeExpr(w, operand, 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, dc, "float") and std.mem.eql(u8, sc, "uint")) {
            try w.writeAll("uintBitsToFloat(");
            try self.writeExpr(w, operand, 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, dc, "float") and std.mem.eql(u8, sc, "int")) {
            try w.writeAll("intBitsToFloat(");
            try self.writeExpr(w, operand, 1);
            try w.writeByte(')');
            return;
        }
        if ((std.mem.eql(u8, dc, "uint") and std.mem.eql(u8, sc, "int")) or (std.mem.eql(u8, dc, "int") and std.mem.eql(u8, sc, "uint"))) {
            try self.writeGType(w, dst);
            try w.writeByte('(');
            try self.writeExpr(w, operand, 1);
            try w.writeByte(')');
            return;
        }
        return self.err(loc, "as_type from '{s}' to '{s}' has no GLSL 450 lowering", .{ src, dst });
    }

    fn writeCombinedSampler(self: *Gen, w: *Writer, base: *const ast.Expr, samplerArg: *const ast.Expr, info: TexInfo, compare: bool) anyerror!void {
        try w.writeAll(samplerCombinedType(info, compare));
        try w.writeByte('(');
        try self.writeExpr(w, base, 15);
        try w.writeAll(", ");
        try self.writeExpr(w, samplerArg, 1);
        try w.writeByte(')');
    }

    fn writeTexCoord(self: *Gen, w: *Writer, info: TexInfo, coord: *const ast.Expr) anyerror!void {
        switch (info.dim) {
            .d1 => {
                try w.writeAll("int(");
                try self.writeExpr(w, coord, 1);
                try w.writeByte(')');
            },
            .d2, .cube => {
                try w.writeAll("ivec2(");
                try self.writeExpr(w, coord, 1);
                try w.writeByte(')');
            },
            .d3, .d2Array, .cubeArray => {
                try w.writeAll("ivec3(");
                try self.writeExpr(w, coord, 1);
                try w.writeByte(')');
            },
        }
    }

    fn writeTextureCall(self: *Gen, w: *Writer, base: *const ast.Expr, method: []const u8, args: []*ast.Expr, loc: diag.Loc) anyerror!void {
        const bi = try self.exprInfo(base);
        const info = bi.tex orelse return self.err(loc, "method '{s}' is only supported on texture parameters in GLSL output", .{method});
        if (isTexSampleMethod(method)) {
            if (std.mem.eql(u8, method, "sample_compare") or std.mem.eql(u8, method, "sample_grad") or std.mem.eql(u8, method, "sample_level")) {
                // handled below
            } else if (args.len >= 2) {
                if (std.mem.eql(u8, method, "sample") or std.mem.eql(u8, method, "sample_bias")) {
                    if (info.dim == .d2Array or info.dim == .cubeArray) {
                        if (args.len < 3) return self.err(loc, "texture method '{s}' needs an array slice argument", .{method});
                        try w.writeAll("texture(");
                        try self.writeCombinedSampler(w, base, args[0], info, false);
                        if (info.dim == .d2Array) try w.writeAll(", vec3(") else try w.writeAll(", vec4(");
                        try self.writeExpr(w, args[1], 1);
                        try w.writeAll(", float(");
                        try self.writeExpr(w, args[2], 1);
                        try w.writeAll("))");
                        if (args.len >= 4) {
                            try w.writeAll(", ");
                            try self.writeExpr(w, args[3], 1);
                        } else if (std.mem.eql(u8, method, "sample_bias")) {
                            try w.writeAll(", 0.0");
                        }
                        try w.writeByte(')');
                        return;
                    }
                    try w.writeAll("texture(");
                    try self.writeCombinedSampler(w, base, args[0], info, false);
                    try w.writeAll(", ");
                    try self.writeExpr(w, args[1], 1);
                    if (args.len >= 3) {
                        try w.writeAll(", ");
                        try self.writeExpr(w, args[2], 1);
                    } else if (std.mem.eql(u8, method, "sample_bias")) {
                        try w.writeAll(", 0.0");
                    }
                    try w.writeByte(')');
                    return;
                }
            }
        }
        if (std.mem.eql(u8, method, "sample_level")) {
            if (args.len < 2) return self.err(loc, "texture method 'sample_level' needs a sampler and coordinates", .{});
            try w.writeAll("textureLod(");
            try self.writeCombinedSampler(w, base, args[0], info, false);
            try w.writeAll(", ");
            try self.writeExpr(w, args[1], 1);
            try w.writeAll(", ");
            if (args.len >= 3) try self.writeExpr(w, args[2], 1) else try w.writeAll("0.0");
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, method, "sample_grad")) {
            if (args.len < 4) return self.err(loc, "texture method 'sample_grad' needs a sampler, coordinates and two gradients", .{});
            try w.writeAll("textureGrad(");
            try self.writeCombinedSampler(w, base, args[0], info, false);
            try w.writeAll(", ");
            try self.writeExpr(w, args[1], 1);
            try w.writeAll(", ");
            try self.writeExpr(w, args[2], 1);
            try w.writeAll(", ");
            try self.writeExpr(w, args[3], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, method, "sample_compare")) {
            if (args.len < 3) return self.err(loc, "texture method 'sample_compare' needs a sampler, coordinates and a compare value", .{});
            try w.writeAll("texture(");
            try self.writeCombinedSampler(w, base, args[0], info, true);
            switch (info.dim) {
                .d2 => {
                    try w.writeAll(", vec3(");
                    try self.writeExpr(w, args[1], 1);
                    try w.writeAll(", ");
                    try self.writeExpr(w, args[2], 1);
                    try w.writeAll("))");
                },
                .cube => {
                    try w.writeAll(", vec4(");
                    try self.writeExpr(w, args[1], 1);
                    try w.writeAll(", ");
                    try self.writeExpr(w, args[2], 1);
                    try w.writeAll("))");
                },
                .d2Array => {
                    if (args.len < 4) return self.err(loc, "texture method 'sample_compare' on an array texture needs a slice or level", .{});
                    try w.writeAll(", vec4(");
                    try self.writeExpr(w, args[1], 1);
                    try w.writeAll(", float(");
                    try self.writeExpr(w, args[2], 1);
                    try w.writeAll("), ");
                    try self.writeExpr(w, args[3], 1);
                    try w.writeAll("))");
                },
                else => return self.err(loc, "sample_compare on this texture dimension is not supported in GLSL output", .{}),
            }
            return;
        }
        if (std.mem.eql(u8, method, "gather") or std.mem.eql(u8, method, "gather_compare")) {
            if (args.len < 2) return self.err(loc, "texture method '{s}' needs a sampler and coordinates", .{method});
            const compare = std.mem.eql(u8, method, "gather_compare");
            try w.writeAll("textureGather(");
            try self.writeCombinedSampler(w, base, args[0], info, compare);
            try w.writeAll(", ");
            try self.writeExpr(w, args[1], 1);
            if (args.len >= 3) {
                try w.writeAll(", ");
                try self.writeExpr(w, args[2], 1);
            }
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, method, "read")) {
            if (args.len < 1) return self.err(loc, "texture method 'read' needs coordinates", .{});
            if (info.isImage()) {
                try w.writeAll("imageLoad(");
                try self.writeExpr(w, base, 15);
                try w.writeAll(", ");
                try self.writeTexCoord(w, info, args[0]);
                try w.writeByte(')');
                return;
            }
            try w.writeAll("texelFetch(");
            try self.writeExpr(w, base, 15);
            try w.writeAll(", ");
            if (info.dim == .d2Array) {
                if (args.len < 2) return self.err(loc, "texture method 'read' on an array texture needs a slice or level", .{});
                try w.writeAll("ivec3(ivec2(");
                try self.writeExpr(w, args[0], 1);
                try w.writeAll("), int(");
                try self.writeExpr(w, args[1], 1);
                try w.writeAll("))");
                try w.writeAll(", ");
                if (args.len >= 3) {
                    try w.writeAll("int(");
                    try self.writeExpr(w, args[2], 1);
                    try w.writeByte(')');
                } else try w.writeByte('0');
            } else {
                try self.writeTexCoord(w, info, args[0]);
                try w.writeAll(", ");
                if (args.len >= 2) {
                    try w.writeAll("int(");
                    try self.writeExpr(w, args[1], 1);
                    try w.writeByte(')');
                } else try w.writeByte('0');
            }
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, method, "write")) {
            if (!info.isImage()) return self.err(loc, "texture method 'write' requires an image texture", .{});
            if (args.len < 2) return self.err(loc, "texture method 'write' needs a value and coordinates", .{});
            try w.writeAll("imageStore(");
            try self.writeExpr(w, base, 15);
            try w.writeAll(", ");
            if (info.dim == .d2Array or info.dim == .cubeArray) {
                if (args.len < 3) return self.err(loc, "texture method 'write' on an array texture needs a slice", .{});
                try w.writeAll("ivec3(ivec2(");
                try self.writeExpr(w, args[1], 1);
                try w.writeAll("), int(");
                try self.writeExpr(w, args[2], 1);
                try w.writeAll("))");
            } else {
                try self.writeTexCoord(w, info, args[1]);
            }
            try w.writeAll(", ");
            try self.writeExpr(w, args[0], 1);
            try w.writeByte(')');
            return;
        }
        if (std.mem.eql(u8, method, "get_width") or std.mem.eql(u8, method, "get_height") or std.mem.eql(u8, method, "get_depth")) {
            const comp: []const u8 = if (std.mem.eql(u8, method, "get_width")) "x" else if (std.mem.eql(u8, method, "get_height")) "y" else "z";
            if (info.isImage()) {
                try w.writeAll("uint(imageSize(");
                try self.writeExpr(w, base, 15);
                try w.print(").{s})", .{comp});
            } else {
                try w.writeAll("uint(textureSize(");
                try self.writeExpr(w, base, 15);
                try w.print(", 0).{s})", .{comp});
            }
            return;
        }
        if (std.mem.eql(u8, method, "get_array_size")) {
            if (info.dim == .d2Array or info.dim == .cubeArray) {
                if (info.isImage()) {
                    try w.writeAll("uint(imageSize(");
                    try self.writeExpr(w, base, 15);
                    try w.writeAll(").z)");
                } else {
                    try w.writeAll("uint(textureSize(");
                    try self.writeExpr(w, base, 15);
                    try w.writeAll(", 0).z)");
                }
            } else {
                try w.writeAll("1u");
            }
            return;
        }
        if (std.mem.eql(u8, method, "get_num_mip_levels")) {
            if (info.isImage()) {
                try w.writeAll("1u");
            } else {
                try w.writeAll("uint(textureQueryLevels(");
                try self.writeExpr(w, base, 15);
                try w.writeAll("))");
            }
            return;
        }
        if (std.mem.eql(u8, method, "fence")) {
            try w.writeAll("memoryBarrierImage()");
            return;
        }
        return self.err(loc, "texture method '{s}' has no GLSL 450 lowering", .{method});
    }

// __GLSL_APPEND__
};

// Lowers a checked translation unit to Vulkan GLSL 450 source.
pub fn generate(alloc: Allocator, unit: *const ast.Unit, rep: *diag.Reporter, opts: Options) ![]u8 {
    var g = try Gen.init(alloc, unit, rep, opts);
    return g.run();
}
