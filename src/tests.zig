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
const compiler = @import("compiler.zig");

test {
    _ = @import("lexer.zig");
    _ = @import("preprocess.zig");
    _ = @import("parser.zig");
    _ = @import("sema.zig");
    _ = @import("codegen.zig");
    _ = @import("glsl.zig");
}

fn compileSource(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    var dummy = diag.SourceMap{};
    var rep = diag.Reporter{ .sm = &dummy, .quiet = true };
    return compiler.compile(arena, "test.asl", src, null, &rep);
}

fn compileGlslOk(arena: std.mem.Allocator, src: []const u8, entry: ?[]const u8) ![]const u8 {
    var dummy = diag.SourceMap{};
    var rep = diag.Reporter{ .sm = &dummy, .quiet = true };
    const out = try compiler.compileWithOptions(arena, "test.asl", src, null, &rep, .{
        .target = .glsl,
        .entry = entry,
        .local_size = .{ 8, 4, 1 },
    });
    try std.testing.expectEqual(@as(u32, 0), rep.errors);
    return out;
}

fn expectGlslError(src: []const u8, entry: ?[]const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var dummy = diag.SourceMap{};
    var rep = diag.Reporter{ .sm = &dummy, .quiet = true };
    const result = compiler.compileWithOptions(arena_state.allocator(), "test.asl", src, null, &rep, .{
        .target = .glsl,
        .entry = entry,
    });
    try std.testing.expectError(error.CompileError, result);
    try std.testing.expect(rep.errors > 0);
}

fn expectCompileError(src: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var dummy = diag.SourceMap{};
    var rep = diag.Reporter{ .sm = &dummy, .quiet = true };
    const result = compiler.compile(arena_state.allocator(), "test.asl", src, null, &rep);
    try std.testing.expectError(error.CompileError, result);
    try std.testing.expect(rep.errors > 0);
}

fn compileOk(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    var dummy = diag.SourceMap{};
    var rep = diag.Reporter{ .sm = &dummy, .quiet = true };
    const out = try compiler.compile(arena, "test.asl", src, null, &rep);
    try std.testing.expectEqual(@as(u32, 0), rep.errors);
    return out;
}

test "vertex and fragment entry points" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\#include <metal_stdlib>
        \\using namespace metal;
        \\
        \\struct VertexIn {
        \\    [[attribute(0)]] float3 position;
        \\    [[attribute(1)]] float2 uv;
        \\};
        \\
        \\struct VertexOut {
        \\    float4 position [[position]];
        \\    float2 uv;
        \\};
        \\
        \\vertex VertexOut vertexMain(VertexIn in [[stage_in]],
        \\                            constant float4x4& mvp [[buffer(0)]]) {
        \\    VertexOut out;
        \\    out.position = mvp * float4(in.position, 1.0);
        \\    out.uv = in.uv;
        \\    return out;
        \\}
        \\
        \\fragment float4 fragmentMain(VertexOut in [[stage_in]],
        \\                             texture2d<float> tex [[texture(0)]],
        \\                             sampler samp [[sampler(0)]]) {
        \\    float4 color = tex.sample(samp, in.uv);
        \\    return color * 0.5 + 0.5;
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "#include <metal_stdlib>") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "#include <metal_stdlib>"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "using namespace metal;"));
    try std.testing.expect(std.mem.indexOf(u8, out, "vertex VertexOut vertexMain(") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "constant float4x4& mvp [[buffer(0)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "fragment float4 fragmentMain(") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "texture2d<float> tex [[texture(0)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[[stage_in]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tex.sample(samp, in.uv)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float4 position [[position]];") != null);
}

test "compute kernel with textures, buffers and atomics" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\kernel void compute(texture2d<float, access::read> input [[texture(0)]],
        \\                    device float* output [[buffer(0)]],
        \\                    device atomic_uint* counter [[buffer(1)]],
        \\                    uint gid [[thread_position_in_grid]]) {
        \\    float v = input.read(uint2(gid, 0), 0).x;
        \\    output[gid] = v * 2.0;
        \\    atomic_fetch_add_explicit(counter, 1, memory_order_relaxed);
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "kernel void compute(") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "texture2d<float, access::read> input [[texture(0)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "device float* output [[buffer(0)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "device atomic_uint* counter [[buffer(1)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "uint gid [[thread_position_in_grid]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "atomic_fetch_add_explicit(counter, 1, memory_order_relaxed)") != null);
}

test "preprocessor macros and conditionals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\#define SCALE 2.0
        \\#define MUL(a, b) ((a) * (b))
        \\#if defined(USE_TINT)
        \\#define BIAS 0.25
        \\#else
        \\#define BIAS 0.0
        \\#endif
        \\float helper(float x) {
        \\    return MUL(x, SCALE) + BIAS;
        \\}
        \\#if 1 + 1 == 2
        \\float two(float x) { return x * 2.0; }
        \\#endif
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "return x * 2.0 + 0.0;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float two(float x)") != null);
}

test "structs with nested arrays and swizzles" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\struct Light {
        \\    float3 direction;
        \\    half intensity;
        \\};
        \\struct Scene {
        \\    Light lights[4];
        \\    float4x4 viewProjection;
        \\};
        \\float3 shade(constant Scene& scene [[buffer(0)]], uint i) {
        \\    float3 d = scene.lights[i].direction;
        \\    float4 p = scene.viewProjection * float4(d, 1.0);
        \\    return p.xyz * float(scene.lights[i].intensity) + float3(0.1, 0.2, 0.3);
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "struct Scene") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Light lights[4];") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "return p.xyz * float(scene.lights[i].intensity)") != null);
}

test "control flow statements" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\float accumulate(device float* data [[buffer(0)]], constant uint& count [[buffer(1)]]) {
        \\    float sum = 0.0;
        \\    for (uint i = 0; i < count; i++) {
        \\        float v = data[i];
        \\        if (v < 0.0) {
        \\            continue;
        \\        } else if (v > 10.0) {
        \\            break;
        \\        }
        \\        switch (int(v)) {
        \\        case 0:
        \\            sum += 1.0;
        \\            break;
        \\        case 1:
        \\            sum += 2.0;
        \\            break;
        \\        default:
        \\            sum += v;
        \\            break;
        \\        }
        \\    }
        \\    uint n = 0;
        \\    while (n < 3) {
        \\        sum *= 2.0;
        \\        n++;
        \\    }
        \\    do {
        \\        sum += 1.0;
        \\    } while (sum < 100.0);
        \\    return sum;
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "for (uint i = 0; i < count; i++) {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "switch (int(v)) {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "case 0:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "while (sum < 100.0);") != null);
}

test "enums aliases and constants" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\using Color = float4;
        \\enum Mode { FAST = 1, FANCY = 2 };
        \\constant int N = 4;
        \\float4 tint(Color c, constant float4* palette [[buffer(0)]]) {
        \\    float4 total = float4(0.0);
        \\    for (int i = 0; i < N; ++i) {
        \\        total += palette[i] * c;
        \\    }
        \\    return total;
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "using Color = float4;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "enum Mode {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "constant int N = 4;") != null);
}

test "rejects unknown type" {
    try expectCompileError("void f() { Unknown x; }");
}

test "rejects undeclared identifier" {
    try expectCompileError("float f(float x) { return x + missing; }");
}

test "rejects type mismatch in assignment" {
    try expectCompileError("void f() { float3 v = float3(1.0); v = 2; }");
}

test "rejects swizzle out of range" {
    try expectCompileError("float f(float3 v) { return v.w; }");
}

test "rejects duplicate swizzle assignment" {
    try expectCompileError("void f() { float4 v = float4(0.0); v.xx = float2(1.0); }");
}

test "rejects assignment to const" {
    try expectCompileError("float f(const float x) { x = 2.0; return x; }");
}

test "rejects vector size mismatch" {
    try expectCompileError("float3 f(float2 a, float3 b) { return a + b; }");
}

test "rejects entry point parameter without binding" {
    try expectCompileError("fragment float4 f(float4 x) { return x; }");
}

test "rejects duplicate buffer index" {
    try expectCompileError(
        \\kernel void k(device float* a [[buffer(0)]], device float* b [[buffer(0)]]) {
        \\    a[0] = b[0];
        \\}
    );
}

test "rejects kernel with non void return" {
    try expectCompileError("kernel float k(uint gid [[thread_position_in_grid]]) { return 0.0; }");
}

test "rejects wrong math argument count" {
    try expectCompileError("float f(float x) { return clamp(x, 0.0); }");
}

test "rejects recursive struct by value" {
    try expectCompileError(
        \\struct Node { Node next; };
        \\void f() {}
    );
}

test "rejects non constant array size" {
    try expectCompileError("void f(float n) { float a[n]; }");
}

test "rejects unterminated conditional" {
    try expectCompileError(
        \\#if 1
        \\float f() { return 1.0; }
    );
}

test "rejects unknown attribute" {
    try expectCompileError(
        \\struct S { float4 p [[not_a_real_attribute]]; };
        \\void f() {}
    );
}

test "rejects stage_in member without attribute in vertex struct" {
    try expectCompileError(
        \\struct In { float3 p; };
        \\vertex float4 v(In in [[stage_in]]) { return float4(in.p, 1.0); }
    );
}

test "rejects texture read on write only texture" {
    try expectCompileError(
        \\kernel void k(texture2d<float, access::write> t [[texture(0)]],
        \\              uint gid [[thread_position_in_grid]]) {
        \\    float4 v = t.read(uint2(gid, 0));
        \\    t.write(v, uint2(gid, 0));
        \\}
    );
}

test "rejects wrong stage helper call" {
    try expectCompileError(
        \\float helper(float x) { return x; }
        \\void f() { helper(1.0, 2.0); }
    );
}

test "sampler state declaration" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\constexpr sampler linearSampler(coord::normalized,
        \\                                address::clamp_to_edge,
        \\                                filter::linear);
        \\float4 sampleIt(texture2d<float> tex, sampler s, float2 uv) {
        \\    return tex.sample(s, uv);
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "constexpr sampler linearSampler = sampler(coord::normalized, address::clamp_to_edge, filter::linear);") != null);
}

test "entry point attribute syntax" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\[[vertex]] float4 vmain(uint vid [[vertex_id]]) {
        \\    return float4(float(vid), 0.0, 0.0, 1.0);
        \\}
        \\[[kernel]] void kmain(uint gid [[thread_position_in_grid]]) {
        \\    if (gid == 0) { return; }
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "vertex float4 vmain(") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "kernel void kmain(") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[[vertex]]") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[[kernel]]") == null);
}

test "boolean vector operators and any all" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\bool check(float4 a, float4 b) {
        \\    bool4 both = (a > 0.0) & (b > 0.0);
        \\    bool4 either = (a < 0.0) | (b < 0.0);
        \\    return all(both) && any(either);
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "bool4 both = a > 0.0 & b > 0.0;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "return all(both) && any(either);") != null);
}

test "include loader resolves quoted includes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const TestLoader = struct {
        fn load(ctx: *anyopaque, alloc: std.mem.Allocator, including_file: []const u8, path: []const u8) ?[]const u8 {
            _ = ctx;
            _ = including_file;
            if (std.mem.endsWith(u8, path, "common.asl")) {
                return alloc.dupe(u8, "struct Pair { float a; float b; };\n") catch null;
            }
            return null;
        }
    };
    var ctx: u8 = 0;
    const loader = compiler.IncludeLoader{ .ctx = &ctx, .loadFn = TestLoader.load };
    var dummy = diag.SourceMap{};
    var rep = diag.Reporter{ .sm = &dummy, .quiet = true };
    const src =
        \\#include "common.asl"
        \\float sum(Pair p) { return p.a + p.b; }
    ;
    const out = try compiler.compile(arena, "shaders/main.asl", src, loader, &rep);
    try std.testing.expect(std.mem.indexOf(u8, out, "struct Pair {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float sum(Pair p) {") != null);
}

test "as_type bitcast and pointer arrow access" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\struct Item { float value; float3 pos; };
        \\uint floatBits(float x) { return as_type<uint>(x); }
        \\float readItem(device Item* items [[buffer(0)]], uint i) {
        \\    device Item* it = items + i;
        \\    it++;
        \\    --it;
        \\    it += 1;
        \\    return it->value + items->value;
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "return as_type<uint>(x);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "device Item* it = items + i;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "it->value + items->value") != null);
}

test "rejects as_type size mismatch" {
    try expectCompileError("uint2 f(float x) { return as_type<uint2>(x); }");
}

test "constant buffer is read only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\kernel void k(constant float* data [[buffer(0)]],
        \\              device float* out [[buffer(1)]],
        \\              uint gid [[thread_position_in_grid]]) {
        \\    out[gid] = data[gid] * 2.0;
        \\}
    ;
    _ = try compileOk(arena, src);
    try expectCompileError(
        \\kernel void k(constant float* data [[buffer(0)]], uint gid [[thread_position_in_grid]]) {
        \\    data[gid] = 1.0;
        \\}
    );
}

test "pragma once include guard" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const GuardLoader = struct {
        fn load(ctx: *anyopaque, alloc: std.mem.Allocator, including_file: []const u8, path: []const u8) ?[]const u8 {
            _ = ctx;
            _ = including_file;
            if (std.mem.endsWith(u8, path, "guard.asl")) {
                return alloc.dupe(u8, "#pragma once\nstruct Guard { float x; };\n") catch null;
            }
            return null;
        }
    };
    var ctx: u8 = 0;
    const loader = compiler.IncludeLoader{ .ctx = &ctx, .loadFn = GuardLoader.load };
    var dummy = diag.SourceMap{};
    var rep = diag.Reporter{ .sm = &dummy, .quiet = true };
    const src =
        \\#include "guard.asl"
        \\#include "guard.asl"
        \\float use(Guard g) { return g.x; }
    ;
    const out = try compiler.compile(arena, "main.asl", src, loader, &rep);
    try std.testing.expect(std.mem.indexOf(u8, out, "struct Guard {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "#pragma once") == null);
}

test "enum underlying type and global direct init" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\enum Flags : uint { NONE = 0, READ = 1, WRITE = 2 };
        \\constant float kScale(2.0);
        \\float apply(float x) { return x * kScale; }
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "enum Flags : uint {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "constant float kScale = float(2.0);") != null);
}

test "extended math and simdgroup builtins" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\float4 mathTest(float4 a, float4 b) {
        \\    float4 c = fast::sin(a) + saturate(b);
        \\    uint4 bits = as_type<uint4>(c);
        \\    uint count = popcount(bits.x) + clz(bits.y) + rotate(bits.z, 3u);
        \\    float4 r = mix(a, b, 0.5) * float(count);
        \\    return normalize(r) + cbrt(a) + frac(b);
        \\}
        \\kernel void reduce(device float* data [[buffer(0)]], uint gid [[thread_position_in_grid]]) {
        \\    float total = simd_sum(data[gid]);
        \\    if (simd_is_first()) { data[gid] = total; }
        \\    threadgroup_barrier(mem_flags::mem_threadgroup);
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "fast::sin(a) + saturate(b)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "as_type<uint4>(c)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float total = simd_sum(data[gid]);") != null);
}

test "unary minus does not merge with negative operands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "float f(float x) { return - -x + -(-x); }";
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "-(-x) + -(-x)") != null);
}

test "sizeof and static_assert" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\struct Packet { float4 a; float2 b; };
        \\static_assert(sizeof(float4) == 16, "float4 size");
        \\static_assert(sizeof(Packet) == 32, "packet size");
        \\float f() {
        \\    static_assert(sizeof(uint) == 4, "uint size");
        \\    return sizeof(float3) > 0 ? 1.0 : 0.0;
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "static_assert") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "return sizeof(float3) > 0 ? 1.0 : 0.0;") != null);
}

test "rejects failing static_assert" {
    try expectCompileError("static_assert(sizeof(float3) == 8, \"bad size\");");
}

test "rejects unknown type in sizeof" {
    try expectCompileError("uint f() { return sizeof(Missing); }");
}

test "reference parameters overloads and auto" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\void scale(float& x, float s) { x *= s; }
        \\float add(float a, float b) { return a + b; }
        \\float3 add(float3 a, float3 b) { return a + b; }
        \\float use() {
        \\    auto v = 3.0;
        \\    scale(v, 2.0);
        \\    auto w = add(float3(1.0), float3(2.0));
        \\    return add(v, w.x);
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "void scale(float& x, float s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "auto v = 3.0;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "auto w = add(float3(1.0), float3(2.0));") != null);
}

test "rejects non lvalue reference argument" {
    try expectCompileError(
        \\void scale(float& x) { x = 1.0; }
        \\void f() { scale(2.0); }
    );
}

test "rejects const argument for mutable reference" {
    try expectCompileError(
        \\void scale(float& x) { x *= 2.0; }
        \\float f() { const float v = 1.0; scale(v); return v; }
    );
}

test "rejects ambiguous overload call" {
    try expectCompileError(
        \\float pick(float x) { return x; }
        \\float pick(double x) { return float(x); }
        \\float f() { return pick(1); }
    );
}

test "rejects stage mismatched builtin attributes" {
    try expectCompileError(
        \\vertex float4 v(uint gid [[thread_position_in_grid]]) { return float4(0.0); }
    );
    try expectCompileError(
        \\kernel void k(uint vid [[vertex_id]]) { }
    );
}

test "rejects texture sample without coordinates" {
    try expectCompileError(
        \\fragment float4 f(texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        \\    return tex.sample(s);
        \\}
    );
}

test "nested template cast and array template parameter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\float4 toVec(float4 x) { return static_cast<vec<float, 4>>(x); }
        \\float sumPairs(array<vec<float, 4>, 2> a) { return a[0].x + a[1].y; }
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "return (vec<float, 4>)x;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "array<vec<float, 4>, 2> a") != null);
}

test "macro stringize and token paste" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\#define STR(x) #x
        \\#define CAT(a, b) a ## b
        \\#define WRAP(v) CAT(v, Value)
        \\static_assert(1 == 1, STR(ok));
        \\float WRAP(My)(float x) { return x; }
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "float MyValue(float x)") != null);
}

test "glsl vertex and fragment entry points" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\struct VertexIn {
        \\    [[attribute(0)]] float3 position;
        \\    [[attribute(1)]] float2 uv;
        \\};
        \\struct VertexOut {
        \\    float4 position [[position]];
        \\    float2 uv;
        \\};
        \\vertex VertexOut vertexMain(VertexIn in [[stage_in]], constant float4x4& mvp [[buffer(0)]]) {
        \\    VertexOut out;
        \\    out.position = mvp * float4(in.position, 1.0);
        \\    out.uv = in.uv;
        \\    return out;
        \\}
        \\fragment float4 fragmentMain(VertexOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler samp [[sampler(0)]]) {
        \\    return tex.sample(samp, in.uv);
        \\}
    ;
    const vert = try compileGlslOk(arena, src, "vertexMain");
    try std.testing.expect(std.mem.indexOf(u8, vert, "#version 450\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, vert, "layout(set = 0, binding = 0, std140) uniform AlloyBlock_mvp { mat4x4 mvp; };") != null);
    try std.testing.expect(std.mem.indexOf(u8, vert, "layout(location = 0) in vec3 _in_position;") != null);
    try std.testing.expect(std.mem.indexOf(u8, vert, "layout(location = 0) out vec2 _out_uv;") != null);
    try std.testing.expect(std.mem.indexOf(u8, vert, "VertexOut vertexMain(VertexIn in_)") != null);
    try std.testing.expect(std.mem.indexOf(u8, vert, "gl_Position = _ret.position;") != null);
    const frag = try compileGlslOk(arena, src, "fragmentMain");
    try std.testing.expect(std.mem.indexOf(u8, frag, "layout(set = 1, binding = 0) uniform texture2D tex;") != null);
    try std.testing.expect(std.mem.indexOf(u8, frag, "layout(set = 2, binding = 0) uniform sampler samp;") != null);
    try std.testing.expect(std.mem.indexOf(u8, frag, "texture(sampler2D(tex, samp), in_.uv)") != null);
    try std.testing.expect(std.mem.indexOf(u8, frag, "_alloy_color = vec4(fragmentMain(in_));") != null);
}

test "glsl compute kernel buffers textures and atomics" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\kernel void compute(texture2d<float, access::read> input [[texture(0)]],
        \\                    device float* output [[buffer(0)]],
        \\                    device atomic_uint* counter [[buffer(1)]],
        \\                    uint gid [[thread_position_in_grid]]) {
        \\    float v = input.read(uint2(gid, 0), 0).x;
        \\    output[gid] = v * 2.0;
        \\    atomic_fetch_add_explicit(counter, 1, memory_order_relaxed);
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "layout(set = 1, binding = 0) uniform texture2D input_;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "layout(set = 0, binding = 0, std430) buffer AlloyBlock_output_ { float output_[]; };") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "texelFetch(input_, ivec2(uvec2(gid, 0)), int(0))") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "atomicAdd(counter[0], uint(1));") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "layout(local_size_x = 8, local_size_y = 4, local_size_z = 1) in;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "compute(gl_GlobalInvocationID.x);") != null);
}

test "glsl rejects multiple entry points and pointer locals" {
    try expectGlslError(
        \\vertex float4 v() { return float4(0.0); }
        \\fragment float4 f() { return float4(1.0); }
    , null);
    try expectGlslError(
        \\fragment float4 frag(device float* d [[buffer(0)]]) {
        \\    device float* p = d;
        \\    return float4(p[0]);
        \\}
    , null);
}

test "glsl lowers enums samplers booleans and bitcasts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        \\enum Mode : uint { NONE = 0, FAST = 1 };
        \\constant int N = 4;
        \\fragment float4 frag(float4 pos [[position]], texture2d<float> tex [[texture(0)]]) {
        \\    float4 c = tex.sample(linearSampler, pos.xy);
        \\    uint bits = as_type<uint>(c.x);
        \\    bool ok = all((c > 0.0) & (pos < 1.0));
        \\    float4 r = Mode::FAST == N ? c : float4(float(bits));
        \\    return r + float(sizeof(float4));
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "const uint Mode_FAST = 1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "uniform sampler linearSampler;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "texture(sampler2D(tex, linearSampler), pos.xy)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "floatBitsToUint(c.x)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "greaterThan(") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float(16)") != null);
}

test "nested vector and matrix templates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\float test(vec<float, 3> a, mat<float, 3, 3> m) {
        \\    vec<float, 3> r = m * a;
        \\    return dot(r, a);
        \\}
    ;
    const out = try compileOk(arena, src);
    try std.testing.expect(std.mem.indexOf(u8, out, "float test(vec<float, 3> a, mat<float, 3, 3> m) {") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "vec<float, 3> r = m * a;") != null);
}

test "glsl specialises pointer helper parameters per buffer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\struct Item { float value; float3 pos; };
        \\float fetch(device Item* items, uint i) {
        \\    return items[i].value + items->value * 0.5 + items[i].pos.y;
        \\}
        \\void writeAt(device float* out, uint i, float v) {
        \\    out[i] = v;
        \\}
        \\void write2(device float* out, uint i, float v) {
        \\    writeAt(out + i, 0, v);
        \\    *out = v;
        \\}
        \\void saxpy(device float* y, device float* x, uint i, float a) {
        \\    y[i] = a * x[i] + y[i];
        \\}
        \\kernel void k(device Item* items [[buffer(0)]], device float* out [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
        \\    float v = fetch(items, gid);
        \\    writeAt(out, gid, v);
        \\    write2(out + 4, gid, v);
        \\    saxpy(out, out + 8, gid, 2.0);
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "int _alloyBase_items, uint i") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "items[_alloyBase_items + int(i)].value") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "items[_alloyBase_items].value") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "out_[_alloyBase_out_ + int(i)] = v;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "(_alloyBase_out_ + int(i))") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "int _alloyBase_y, int _alloyBase_x, uint i, float a") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "_saxpy(0, int(8), gid, 2.0)") != null);
}

test "glsl atomic compare exchange and signed atomics" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\kernel void k(device atomic_int* c [[buffer(0)]], device int* out [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
        \\    int old = atomic_fetch_add_explicit(&c[1], -2, memory_order_relaxed);
        \\    int expected = 0;
        \\    bool ok = atomic_compare_exchange_weak_explicit(&c[1], &expected, 5, memory_order_relaxed, memory_order_relaxed);
        \\    out[gid] = old + (ok ? expected : 0);
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "bool alloyAtomicCAS(int old, inout int expected)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "alloyAtomicCAS(atomicCompSwap(c[int(1)], expected, int(5)), expected)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "atomicAdd(c[int(1)], int(-2))") != null);
}

test "glsl restores block and for loop scopes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\fragment float4 frag(float4 pos [[position]]) {
        \\    float x = 1.0;
        \\    {
        \\        int x = 2;
        \\        pos.x += float(x);
        \\    }
        \\    auto z = x;
        \\    for (int i = 0; i < 2; ++i) { float q = float(i); pos.y += q; }
        \\    return float4(z, 0.0, 0.0, 1.0);
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "}\n    float z = x;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float q = float(i);") != null);
}

test "glsl brace constructors enum class and return" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\enum class Mode : uint { Off = 0, On = 1 };
        \\struct FragOut { float4 color [[color(0)]]; };
        \\fragment FragOut frag(float4 p [[position]]) {
        \\    Mode m = Mode::On;
        \\    return FragOut{ m == Mode::On ? float4(1.0) : float4{0.0, 0.5, 0.25, 1.0} };
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "const uint Mode_Off = 0;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "const uint Mode_On = 1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "return FragOut(m == Mode_On ? vec4(1.0) : vec4(0.0, 0.5, 0.25, 1.0));") != null);
}

test "glsl depth compare array textures and isfinite" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\kernel void k(depth2d_array<float> arr [[texture(0)]], depthcube<float> cube [[texture(1)]], sampler s [[sampler(0)]], device float4* out [[buffer(0)]], uint gid [[thread_position_in_grid]]) {
        \\    float a = arr.sample_compare(s, float2(0.5), 1, 0.4);
        \\    float b = cube.sample_compare(s, float3(0.1, 0.2, 0.3), 0.4);
        \\    float4 v = float4(a, b, 0.0, 1.0);
        \\    bool4 ok = isfinite(v);
        \\    out[gid] = ok.x ? v : float4(0.0);
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "texture(sampler2DArrayShadow(arr, s), vec4(vec2(0.5), float(1), 0.4))") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "texture(samplerCubeShadow(cube, s), vec4(vec3(0.1, 0.2, 0.3), 0.4))") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "equal(not(isnan(v)), not(isinf(v)))") != null);
}

test "glsl auto infers matrices vectors and shadow compare types" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\fragment float4 frag(float4 p [[position]], constant float4x4& mvp [[buffer(0)]], depth2d<float> sh [[texture(0)]], sampler s [[sampler(0)]]) {
        \\    auto a = mvp * p;
        \\    auto b = a.xy;
        \\    auto c = sh.sample_compare(s, b, 0.5);
        \\    auto t = step(0.5, p.xyz);
        \\    auto u = smoothstep(0.0, 1.0, p.xyz);
        \\    auto m = float2x2(1.0, 2.0, 3.0, 4.0) * float2(1.0, 1.0);
        \\    auto n = float2(1.0, 2.0) * float2x2(1.0, 2.0, 3.0, 4.0);
        \\    return float4(c + t.x + u.x, m.x + n.x, a.w, 1.0);
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "vec4 a = mvp * p;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "vec2 b = a.xy;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "float c = texture(sampler2DShadow(sh, s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "vec3 t = step(0.5, p.xyz);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "vec3 u = smoothstep(0.0, 1.0, p.xyz);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "vec2 m = mat2x2(1.0, 2.0, 3.0, 4.0) * vec2(1.0, 1.0);") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "vec2 n = vec2(1.0, 2.0) * mat2x2(1.0, 2.0, 3.0, 4.0);") != null);
}

test "glsl lowers saturating arithmetic erf and literal suffixes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\fragment float4 frag(float4 p [[position]]) {
        \\    int a = addsat(2000000000, 2000000000);
        \\    int b = subsat(-2000000000, 2000000000);
        \\    int2 v = subsat(int2(a, b), int2(1, 2));
        \\    float2 d = erf(p.xy);
        \\    float e = erfc(p.z) + 1.0f;
        \\    int ch = 'A';
        \\    return float4(float(v.x), d.x, e, float(ch));
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ivec2 alloySubSat(ivec2 a, ivec2 b)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "alloyAddSat(2000000000, 2000000000)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "alloySubSat(ivec2(") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "alloyErf(p.xy)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "alloyErfc(p.z) + 1.0;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "int ch = 65;") != null);
}

test "glsl threadgroup pointer helpers shared atomics and inline barrier" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\struct Counter { uint value; int delta; };
        \\float reduce4(threadgroup float* tile, uint tid) {
        \\    return tile[tid] + tile[tid + 64];
        \\}
        \\kernel void k(device Counter* c [[buffer(0)]], uint gid [[thread_position_in_grid]]) {
        \\    threadgroup float tile[128];
        \\    threadgroup atomic_uint localCount;
        \\    tile[gid] = float(gid);
        \\    atomic_fetch_add_explicit(&c[gid].value, 1u, memory_order_relaxed);
        \\    atomic_fetch_add_explicit(localCount, 1u, memory_order_relaxed);
        \\    if (gid > 2) threadgroup_barrier(mem_flags::mem_threadgroup);
        \\    c[gid].delta = int(reduce4(tile, gid) + float(localCount));
        \\}
    ;
    const out = try compileGlslOk(arena, src, null);
    try std.testing.expect(std.mem.indexOf(u8, out, "shared float tile[128];") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "shared uint localCount;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "int _alloyBase_tile, uint tid") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tile[_alloyBase_tile + int(tid)]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "atomicAdd(c[int(gid)].value, uint(1u));") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "atomicAdd(localCount, uint(1u));") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "if (gid > 2) { memoryBarrierShared(); barrier(); }") != null);
}
