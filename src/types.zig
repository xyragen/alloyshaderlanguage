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

pub const Stage = enum { none, vertex, fragment, kernel };

// Address spaces. The first four map to source qualifiers: thread, threadgroup, device, constant.
// "input" is internal and used for entry point inputs.
pub const AddrSpace = enum {
    function,
    workgroup,
    storage,
    uniform,
    input,

    pub fn isBuffer(self: AddrSpace) bool {
        return self == .storage or self == .uniform;
    }
};

pub const Scalar = enum {
    none,
    bool_,
    i8,
    u8,
    i16,
    u16,
    i32,
    u32,
    i64,
    u64,
    f16,
    f32,
    f64,

    pub fn byteSize(self: Scalar) u32 {
        return switch (self) {
            .none => 0,
            .bool_, .i8, .u8 => 1,
            .i16, .u16, .f16 => 2,
            .i32, .u32, .f32 => 4,
            .i64, .u64, .f64 => 8,
        };
    }

    pub fn isFloat(self: Scalar) bool {
        return self == .f16 or self == .f32 or self == .f64;
    }

    pub fn isInt(self: Scalar) bool {
        return switch (self) {
            .i8, .u8, .i16, .u16, .i32, .u32, .i64, .u64 => true,
            else => false,
        };
    }

    pub fn isSigned(self: Scalar) bool {
        return switch (self) {
            .i8, .i16, .i32, .i64, .f16, .f32, .f64 => true,
            else => false,
        };
    }

    pub fn isBool(self: Scalar) bool {
        return self == .bool_;
    }

    pub fn isNumeric(self: Scalar) bool {
        return self.isFloat() or self.isInt();
    }

    pub fn name(self: Scalar) []const u8 {
        return switch (self) {
            .none => "none",
            .bool_ => "bool",
            .i8 => "char",
            .u8 => "uchar",
            .i16 => "short",
            .u16 => "ushort",
            .i32 => "int",
            .u32 => "uint",
            .i64 => "long",
            .u64 => "ulong",
            .f16 => "half",
            .f32 => "float",
            .f64 => "double",
        };
    }
};

pub const Kind = enum {
    void_,
    bool_,
    int_,
    float_,
    vector,
    matrix,
    array,
    struct_,
    pointer,
    texture,
    sampler,
    atomic,
};

pub const TexDim = enum { d1, d2, d3, cube, d2Array, cubeArray };
pub const TexScalar = enum { f32, f16, i32, u32 };
pub const TexAccess = enum { sample, read, write, readWrite };

pub const AttrKind = enum {
    none,
    buffer,
    texture,
    sampler,
    attribute,
    user,
    position,
    point_size,
    color,
    depth,
    stage_in,
    flat,
    vertex_id,
    instance_id,
    vertex_index,
    instance_index,
    thread_position_in_grid,
    threadgroup_position_in_grid,
    thread_position_in_threadgroup,
    threads_per_threadgroup,
    threadgroups_per_grid,
    thread_index_in_threadgroup,
    thread_index_in_simdgroup,
    threads_per_simdgroup,
    simdgroup_index_in_threadgroup,
    front_facing,
    sample_id,
    max_total_threads_per_threadgroup,
    vertex,
    fragment,
    kernel,
};

pub const AttrVal = struct {
    kind: AttrKind = .none,
    idx: u32 = 0,
    dims: [3]u32 = .{ 0, 0, 0 },
    name: []const u8 = "",

    pub fn isBuiltinStageIn(self: AttrVal) bool {
        return switch (self.kind) {
            .position, .point_size, .vertex_id, .instance_id, .vertex_index, .instance_index, .thread_position_in_grid, .threadgroup_position_in_grid, .thread_position_in_threadgroup, .threads_per_threadgroup, .threadgroups_per_grid, .thread_index_in_threadgroup, .thread_index_in_simdgroup, .threads_per_simdgroup, .simdgroup_index_in_threadgroup, .front_facing, .sample_id => true,
            else => false,
        };
    }
};

pub const Field = struct {
    name: []const u8,
    ty: TypeId,
    offset: u32 = 0,
    attrs: []const AttrVal = &.{},
};

pub const TypeId = u32;

pub const Type = struct {
    kind: Kind,
    scalar: Scalar = .none,
    elem: TypeId = 0,
    len: u32 = 0,
    name: []const u8 = "",
    fields: []const Field = &.{},
    size: u32 = 0,
    alignment: u32 = 1,
    space: AddrSpace = .function,
    texDim: TexDim = .d2,
    texSample: TexScalar = .f32,
    texAccess: TexAccess = .sample,
    resolved: bool = true,
};

pub const TypeArena = struct {
    alloc: std.mem.Allocator,
    types: std.ArrayList(Type),
    scalarIds: [13]TypeId = undefined,
    samplerId: TypeId = 0,
    atomicId: TypeId = 0,
    atomicIntId: TypeId = 0,

    pub fn init(alloc: std.mem.Allocator) !TypeArena {
        var self = TypeArena{
            .alloc = alloc,
            .types = .empty,
        };
        const scalars = [_]struct { s: Scalar, k: Kind }{
            .{ .s = .none, .k = .void_ },
            .{ .s = .bool_, .k = .bool_ },
            .{ .s = .i8, .k = .int_ },
            .{ .s = .u8, .k = .int_ },
            .{ .s = .i16, .k = .int_ },
            .{ .s = .u16, .k = .int_ },
            .{ .s = .i32, .k = .int_ },
            .{ .s = .u32, .k = .int_ },
            .{ .s = .i64, .k = .int_ },
            .{ .s = .u64, .k = .int_ },
            .{ .s = .f16, .k = .float_ },
            .{ .s = .f32, .k = .float_ },
            .{ .s = .f64, .k = .float_ },
        };
        for (scalars, 0..) |sc, i| {
            const sz = sc.s.byteSize();
            const t = Type{
                .kind = sc.k,
                .scalar = sc.s,
                .size = sz,
                .alignment = if (sz == 0) 1 else sz,
            };
            try self.types.append(alloc, t);
            self.scalarIds[i] = @intCast(i);
        }
        self.samplerId = try self.add(Type{ .kind = .sampler, .name = "sampler" });
        self.atomicId = try self.add(Type{ .kind = .atomic, .scalar = .u32, .size = 4, .alignment = 4, .name = "atomic_uint" });
        self.atomicIntId = try self.add(Type{ .kind = .atomic, .scalar = .i32, .size = 4, .alignment = 4, .name = "atomic_int" });
        return self;
    }

    pub fn add(self: *TypeArena, t: Type) !TypeId {
        const id: TypeId = @intCast(self.types.items.len);
        try self.types.append(self.alloc, t);
        return id;
    }

    pub fn get(self: *const TypeArena, id: TypeId) *const Type {
        return &self.types.items[id];
    }

    pub fn getMut(self: *TypeArena, id: TypeId) *Type {
        return &self.types.items[id];
    }

    pub fn scalarType(self: *const TypeArena, s: Scalar) TypeId {
        return self.scalarIds[@intFromEnum(s)];
    }

    pub fn voidTy(self: *const TypeArena) TypeId {
        return self.scalarIds[0];
    }
    pub fn boolTy(self: *const TypeArena) TypeId {
        return self.scalarIds[1];
    }
    pub fn i32Ty(self: *const TypeArena) TypeId {
        return self.scalarIds[6];
    }
    pub fn u32Ty(self: *const TypeArena) TypeId {
        return self.scalarIds[7];
    }
    pub fn f32Ty(self: *const TypeArena) TypeId {
        return self.scalarIds[11];
    }

    pub fn isScalar(self: *const TypeArena, id: TypeId) bool {
        const k = self.get(id).kind;
        return k == .void_ or k == .bool_ or k == .int_ or k == .float_;
    }

    pub fn isFloatType(self: *const TypeArena, id: TypeId) bool {
        const t = self.get(id);
        return switch (t.kind) {
            .float_ => true,
            .vector => self.get(t.elem).kind == .float_,
            else => false,
        };
    }

    pub fn isIntType(self: *const TypeArena, id: TypeId) bool {
        const t = self.get(id);
        return switch (t.kind) {
            .int_ => true,
            .vector => self.get(t.elem).kind == .int_,
            else => false,
        };
    }

    pub fn isBoolType(self: *const TypeArena, id: TypeId) bool {
        const t = self.get(id);
        return switch (t.kind) {
            .bool_ => true,
            .vector => self.get(t.elem).kind == .bool_,
            else => false,
        };
    }

    pub fn componentScalar(self: *const TypeArena, id: TypeId) Scalar {
        const t = self.get(id);
        return switch (t.kind) {
            .bool_, .int_, .float_, .void_ => t.scalar,
            .vector => self.get(t.elem).scalar,
            .matrix => self.get(self.get(t.elem).elem).scalar,
            .atomic => t.scalar,
            else => .none,
        };
    }

    pub fn isNumericOrBoolVec(self: *const TypeArena, id: TypeId) bool {
        const t = self.get(id);
        return switch (t.kind) {
            .bool_, .int_, .float_ => true,
            .vector => true,
            else => false,
        };
    }

    pub fn vectorLen(self: *const TypeArena, id: TypeId) u32 {
        const t = self.get(id);
        return switch (t.kind) {
            .vector => t.len,
            else => 1,
        };
    }

    pub fn vector(self: *TypeArena, elem: TypeId, len: u32) !TypeId {
        std.debug.assert(self.get(elem).kind != .vector);
        for (self.types.items, 0..) |t, i| {
            if (t.kind == .vector and t.elem == elem and t.len == len) return @intCast(i);
        }
        const e = self.get(elem).scalar;
        const esz = e.byteSize();
        const align_: u32 = if (len == 3) 4 * esz else len * esz;
        return self.add(Type{
            .kind = .vector,
            .elem = elem,
            .len = len,
            .size = align_,
            .alignment = align_,
        });
    }

    pub fn matrix(self: *TypeArena, colVec: TypeId, cols: u32) !TypeId {
        std.debug.assert(self.get(colVec).kind == .vector);
        for (self.types.items, 0..) |t, i| {
            if (t.kind == .matrix and t.elem == colVec and t.len == cols) return @intCast(i);
        }
        const cv = self.get(colVec);
        return self.add(Type{
            .kind = .matrix,
            .elem = colVec,
            .len = cols,
            .size = cv.size * cols,
            .alignment = cv.alignment,
        });
    }

    pub fn array(self: *TypeArena, elem: TypeId, len: u32) !TypeId {
        for (self.types.items, 0..) |t, i| {
            if (t.kind == .array and t.elem == elem and t.len == len) return @intCast(i);
        }
        const et = self.get(elem);
        const stride = alignUp(et.size, et.alignment);
        return self.add(Type{
            .kind = .array,
            .elem = elem,
            .len = len,
            .size = stride * len,
            .alignment = if (et.alignment == 0) 1 else et.alignment,
        });
    }

    pub fn pointer(self: *TypeArena, pointee: TypeId, space: AddrSpace) !TypeId {
        for (self.types.items, 0..) |t, i| {
            if (t.kind == .pointer and t.elem == pointee and t.space == space) return @intCast(i);
        }
        return self.add(Type{
            .kind = .pointer,
            .elem = pointee,
            .space = space,
            .size = 8,
            .alignment = 8,
        });
    }

    // Creates a named struct type with no fields yet. Call finishStruct after resolving fields.
    pub fn newStructShell(self: *TypeArena, name: []const u8) !TypeId {
        return self.add(Type{
            .kind = .struct_,
            .name = name,
            .fields = &.{},
            .size = 0,
            .alignment = 1,
            .resolved = false,
        });
    }

    // Computes field offsets and struct size and alignment.
    pub fn finishStruct(self: *TypeArena, id: TypeId, fields: []Field) !void {
        var offset: u32 = 0;
        var maxAlign: u32 = 1;
        var hasUnsized = false;
        for (fields, 0..) |*f, i| {
            const ft = self.get(f.ty);
            if (ft.kind == .array and ft.len == 0) {
                hasUnsized = true;
            } else if (hasUnsized) {
                return error.UnsizedArrayNotLast;
            }
            const fa = if (ft.alignment == 0) 1 else ft.alignment;
            offset = alignUp(offset, fa);
            f.offset = offset;
            if (fa > maxAlign) maxAlign = fa;
            if (!(ft.kind == .array and ft.len == 0)) {
                offset += ft.size;
            }
            _ = i;
        }
        const t = self.getMut(id);
        t.fields = fields;
        t.alignment = maxAlign;
        t.size = alignUp(offset, maxAlign);
        t.resolved = true;
    }

    pub fn texture(self: *TypeArena, dim: TexDim, sample: TexScalar, access: TexAccess) !TypeId {
        for (self.types.items, 0..) |t, i| {
            if (t.kind == .texture and t.texDim == dim and t.texSample == sample and t.texAccess == access) return @intCast(i);
        }
        return self.add(Type{
            .kind = .texture,
            .texDim = dim,
            .texSample = sample,
            .texAccess = access,
        });
    }

    pub fn sampler(self: *const TypeArena) TypeId {
        return self.samplerId;
    }

    pub fn atomic(self: *const TypeArena) TypeId {
        return self.atomicId;
    }

    pub fn atomicInt(self: *const TypeArena) TypeId {
        return self.atomicIntId;
    }

    pub fn pointerPointee(self: *const TypeArena, id: TypeId) TypeId {
        return self.get(id).elem;
    }

    pub fn ptrSpace(self: *const TypeArena, id: TypeId) AddrSpace {
        return self.get(id).space;
    }

    // Resolves a builtin type name such as float, half4, float3x3 or texture2d.
    // Texture names are returned without template arguments resolved; the caller handles those.
    pub fn builtinNameToType(self: *const TypeArena, name: []const u8) ?TypeId {
        const scalarNames = [_]struct { n: []const u8, s: Scalar }{
            .{ .n = "void", .s = .none },
            .{ .n = "bool", .s = .bool_ },
            .{ .n = "char", .s = .i8 },
            .{ .n = "uchar", .s = .u8 },
            .{ .n = "short", .s = .i16 },
            .{ .n = "ushort", .s = .u16 },
            .{ .n = "int", .s = .i32 },
            .{ .n = "uint", .s = .u32 },
            .{ .n = "long", .s = .i64 },
            .{ .n = "ulong", .s = .u64 },
            .{ .n = "half", .s = .f16 },
            .{ .n = "float", .s = .f32 },
            .{ .n = "double", .s = .f64 },
        };
        for (scalarNames) |sn| {
            if (std.mem.eql(u8, name, sn.n)) return self.scalarType(sn.s);
        }
        return null;
    }
};

pub fn alignUp(value: u32, alignment: u32) u32 {
    if (alignment <= 1) return value;
    return (value + alignment - 1) / alignment * alignment;
}

pub fn isBuiltinTypeName(name: []const u8) bool {
    if (builtinScalar(name)) |_| return true;
    if (parseVecName(name) != null) return true;
    if (parseMatName(name) != null) return true;
    if (texInfo(name) != null) return true;
    if (std.mem.eql(u8, name, "sampler")) return true;
    return false;
}

pub fn builtinScalar(name: []const u8) ?Scalar {
    const scalarNames = [_]struct { n: []const u8, s: Scalar }{
        .{ .n = "void", .s = .none },
        .{ .n = "bool", .s = .bool_ },
        .{ .n = "char", .s = .i8 },
        .{ .n = "uchar", .s = .u8 },
        .{ .n = "short", .s = .i16 },
        .{ .n = "ushort", .s = .u16 },
        .{ .n = "int", .s = .i32 },
        .{ .n = "uint", .s = .u32 },
        .{ .n = "long", .s = .i64 },
        .{ .n = "ulong", .s = .u64 },
        .{ .n = "half", .s = .f16 },
        .{ .n = "float", .s = .f32 },
        .{ .n = "double", .s = .f64 },
    };
    for (scalarNames) |sn| {
        if (std.mem.eql(u8, name, sn.n)) return sn.s;
    }
    return null;
}

pub const VecName = struct { scalar: Scalar, len: u32 };

pub fn parseVecName(name: []const u8) ?VecName {
    if (name.len < 2) return null;
    const last = name[name.len - 1];
    if (last < '2' or last > '4') return null;
    const base = name[0 .. name.len - 1];
    const s = builtinScalar(base) orelse return null;
    if (s == .none) return null;
    return .{ .scalar = s, .len = last - '0' };
}

pub const MatName = struct { scalar: Scalar, cols: u32, rows: u32 };

pub fn parseMatName(name: []const u8) ?MatName {
    // Pattern: scalarCxR, cols and rows in 2..4.
    if (name.len < 4) return null;
    const rows = name[name.len - 1];
    if (rows < '2' or rows > '4') return null;
    if (name[name.len - 2] != 'x') return null;
    const cols = name[name.len - 3];
    if (cols < '2' or cols > '4') return null;
    const base = name[0 .. name.len - 3];
    const s = builtinScalar(base) orelse return null;
    if (!s.isFloat()) return null;
    return .{ .scalar = s, .cols = cols - '0', .rows = rows - '0' };
}

pub const TexName = struct { dim: TexDim };

pub fn texInfo(name: []const u8) ?TexName {
    const table = [_]struct { n: []const u8, d: TexDim }{
        .{ .n = "texture1d", .d = .d1 },
        .{ .n = "texture2d", .d = .d2 },
        .{ .n = "texture3d", .d = .d3 },
        .{ .n = "texturecube", .d = .cube },
        .{ .n = "texture2d_array", .d = .d2Array },
        .{ .n = "texturecube_array", .d = .cubeArray },
        .{ .n = "depth2d", .d = .d2 },
        .{ .n = "depth2d_array", .d = .d2Array },
        .{ .n = "depthcube", .d = .cube },
        .{ .n = "depthcube_array", .d = .cubeArray },
    };
    for (table) |e| {
        if (std.mem.eql(u8, name, e.n)) return .{ .dim = e.d };
    }
    return null;
}
