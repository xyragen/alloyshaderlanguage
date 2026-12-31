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

const Writer = std.Io.Writer;

fn isEntryAttr(kind: types.AttrKind) bool {
    return kind == .vertex or kind == .fragment or kind == .kernel;
}

fn attrName(kind: types.AttrKind) []const u8 {
    return switch (kind) {
        .none => "",
        .buffer => "buffer",
        .texture => "texture",
        .sampler => "sampler",
        .attribute => "attribute",
        .user => "user",
        .position => "position",
        .point_size => "point_size",
        .color => "color",
        .depth => "depth",
        .stage_in => "stage_in",
        .flat => "flat",
        .vertex_id => "vertex_id",
        .instance_id => "instance_id",
        .vertex_index => "vertex_index",
        .instance_index => "instance_index",
        .thread_position_in_grid => "thread_position_in_grid",
        .threadgroup_position_in_grid => "threadgroup_position_in_grid",
        .thread_position_in_threadgroup => "thread_position_in_threadgroup",
        .threads_per_threadgroup => "threads_per_threadgroup",
        .threadgroups_per_grid => "threadgroups_per_grid",
        .thread_index_in_threadgroup => "thread_index_in_threadgroup",
        .thread_index_in_simdgroup => "thread_index_in_simdgroup",
        .threads_per_simdgroup => "threads_per_simdgroup",
        .simdgroup_index_in_threadgroup => "simdgroup_index_in_threadgroup",
        .front_facing => "front_facing",
        .sample_id => "sample_id",
        .max_total_threads_per_threadgroup => "max_total_threads_per_threadgroup",
        .vertex => "vertex",
        .fragment => "fragment",
        .kernel => "kernel",
    };
}

fn attrHasIndex(kind: types.AttrKind) bool {
    return switch (kind) {
        .buffer, .texture, .sampler, .attribute, .color => true,
        else => false,
    };
}

fn attrHasName(kind: types.AttrKind) bool {
    return kind == .user or kind == .depth;
}

fn printAttrs(w: *Writer, attrs: []const types.AttrVal) !bool {
    var printed = false;
    for (attrs) |a| {
        if (a.kind == .none or isEntryAttr(a.kind)) continue;
        if (printed) try w.writeByte(' ');
        printed = true;
        if (attrHasIndex(a.kind)) {
            try w.print("[[{s}({d})]]", .{ attrName(a.kind), a.idx });
        } else if (attrHasName(a.kind)) {
            try w.print("[[{s}({s})]]", .{ attrName(a.kind), a.name });
        } else if (a.kind == .max_total_threads_per_threadgroup and a.idx != 0) {
            try w.print("[[{s}({d})]]", .{ attrName(a.kind), a.idx });
        } else {
            try w.print("[[{s}]]", .{attrName(a.kind)});
        }
    }
    return printed;
}

fn spaceKeyword(space: types.AddrSpace) ?[]const u8 {
    return switch (space) {
        .function => "thread",
        .workgroup => "threadgroup",
        .storage => "device",
        .uniform => "constant",
        .input => null,
    };
}

fn printQuals(w: *Writer, quals: ast.Qualifiers) !void {
    if (quals.space) |sp| {
        if (spaceKeyword(sp)) |kw| try w.print("{s} ", .{kw});
    }
    if (quals.isConstexpr) {
        try w.writeAll("constexpr ");
    } else if (quals.isConst) {
        try w.writeAll("const ");
    }
    if (quals.isStatic) try w.writeAll("static ");
    if (quals.isInline) try w.writeAll("inline ");
    if (quals.isVolatile) try w.writeAll("volatile ");
}

fn printTypeRef(w: *Writer, tr: *const ast.TypeRef) anyerror!void {
    try printQuals(w, tr.quals);
    try w.writeAll(tr.base);
    if (tr.templateArgs.len > 0) {
        try w.writeByte('<');
        for (tr.templateArgs, 0..) |arg, idx| {
            if (idx > 0) try w.writeAll(", ");
            switch (arg) {
                .ty => |*sub| try printTypeRef(w, sub),
                .expr => |e| try printExpr(w, e, 1),
                .name => |n| try w.writeAll(n),
            }
        }
        try w.writeByte('>');
    }
    var i: u32 = 0;
    while (i < tr.ptrDepth) : (i += 1) try w.writeByte('*');
    if (tr.isRef) try w.writeByte('&');
}

fn writeIndent(w: *Writer, depth: u32) !void {
    var i: u32 = 0;
    while (i < depth) : (i += 1) try w.writeAll("    ");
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

fn printExpr(w: *Writer, e: *const ast.Expr, minPrec: u8) anyerror!void {
    const prec = exprPrec(e);
    const parens = prec < minPrec;
    if (parens) try w.writeByte('(');
    switch (e.*) {
        .intLit => |lit| try w.writeAll(lit.text),
        .floatLit => |lit| try w.writeAll(lit.text),
        .boolLit => |lit| try w.writeAll(if (lit.value) "true" else "false"),
        .stringLit => |lit| try w.writeAll(lit.text),
        .charLit => |lit| try w.writeAll(lit.text),
        .ident => |id| try w.writeAll(id.name),
        .unary => |u| {
            switch (u.op) {
                .postInc, .postDec => {
                    try printExpr(w, u.operand, 15);
                    try w.writeAll(u.op.text());
                },
                else => {
                    try w.writeAll(u.op.text());
                    // level 14 keeps nested prefix unary operators apart from
                    // one another so expressions such as -(-x) stay valid
                    try printExpr(w, u.operand, 14);
                },
            }
        },
        .binary => |b| {
            try printExpr(w, b.lhs, prec);
            try w.print(" {s} ", .{b.op.text()});
            try printExpr(w, b.rhs, prec + 1);
        },
        .assign => |a| {
            try printExpr(w, a.lhs, 2);
            try w.print(" {s} ", .{a.op.text()});
            try printExpr(w, a.rhs, 1);
        },
        .ternary => |t| {
            try printExpr(w, t.cond, 3);
            try w.writeAll(" ? ");
            try printExpr(w, t.then, 2);
            try w.writeAll(" : ");
            try printExpr(w, t.else_, 2);
        },
        .call => |c| {
            try printExpr(w, c.callee, 15);
            try w.writeByte('(');
            for (c.args, 0..) |a, idx| {
                if (idx > 0) try w.writeAll(", ");
                try printExpr(w, a, 1);
            }
            try w.writeByte(')');
        },
        .index => |ix| {
            try printExpr(w, ix.base, 15);
            try w.writeByte('[');
            try printExpr(w, ix.idx, 1);
            try w.writeByte(']');
        },
        .member => |m| {
            try printExpr(w, m.base, 15);
            try w.writeAll(if (m.is_arrow) "->" else ".");
            try w.writeAll(m.name);
        },
        .cast => |c| {
            if (c.is_bitcast) {
                try w.writeAll("as_type<");
                try printTypeRef(w, &c.ty);
                try w.writeAll(">(");
                try printExpr(w, c.operand, 1);
                try w.writeByte(')');
            } else {
                try w.writeByte('(');
                try printTypeRef(w, &c.ty);
                try w.writeByte(')');
                try printExpr(w, c.operand, 13);
            }
        },
        .sizeofType => |st| {
            try w.writeAll("sizeof(");
            try printTypeRef(w, &st.ty);
            try w.writeByte(')');
        },
        .initList => |il| {
            try w.writeAll("{ ");
            for (il.elems, 0..) |el, idx| {
                if (idx > 0) try w.writeAll(", ");
                try printExpr(w, el, 1);
            }
            try w.writeAll(" }");
        },
    }
    if (parens) try w.writeByte(')');
}

fn printVarDeclTail(w: *Writer, v: *const ast.VarDecl) !void {
    try w.writeAll(v.name);
    for (v.arrayDims) |d| {
        try w.writeByte('[');
        try printExpr(w, d, 1);
        try w.writeByte(']');
    }
    if (v.init) |init| {
        try w.writeAll(" = ");
        try printExpr(w, init, 1);
    }
}

fn printVarDecls(w: *Writer, decls: []*ast.VarDecl) anyerror!void {
    if (decls.len == 0) return;
    const first = decls[0];
    if (try printAttrs(w, first.attrs)) try w.writeByte(' ');
    try printTypeRef(w, &first.ty);
    try w.writeByte(' ');
    for (decls, 0..) |v, idx| {
        if (idx > 0) try w.writeAll(", ");
        try printVarDeclTail(w, v);
    }
}

fn printBlock(w: *Writer, b: anytype, depth: u32) anyerror!void {
    try w.writeAll("{\n");
    for (b.stmts) |st| try printStmt(w, st, depth + 1);
    try writeIndent(w, depth);
    try w.writeByte('}');
}

fn needsSemiAfterBlock(st: *const ast.Stmt) bool {
    return st.* == .block or st.* == .ifStmt or st.* == .whileStmt or st.* == .forStmt or st.* == .switchStmt;
}

fn printStmt(w: *Writer, s: *const ast.Stmt, depth: u32) anyerror!void {
    switch (s.*) {
        .block => |b| {
            try writeIndent(w, depth);
            try printBlock(w, b, depth);
            try w.writeByte('\n');
        },
        .varDecl => |decls| {
            try writeIndent(w, depth);
            try printVarDecls(w, decls);
            try w.writeAll(";\n");
        },
        .expr => |ex| {
            try writeIndent(w, depth);
            try printExpr(w, ex.e, 1);
            try w.writeAll(";\n");
        },
        .ifStmt => |i| {
            try writeIndent(w, depth);
            try w.writeAll("if (");
            try printExpr(w, i.cond, 1);
            try w.writeAll(") ");
            try printInlineStmt(w, i.then, depth);
            if (i.else_) |el| {
                try w.writeAll(" else ");
                try printInlineStmt(w, el, depth);
            }
            try w.writeByte('\n');
        },
        .whileStmt => |wh| {
            try writeIndent(w, depth);
            try w.writeAll("while (");
            try printExpr(w, wh.cond, 1);
            try w.writeAll(") ");
            try printInlineStmt(w, wh.body, depth);
            try w.writeByte('\n');
        },
        .doWhileStmt => |dw| {
            try writeIndent(w, depth);
            try w.writeAll("do ");
            try printInlineStmt(w, dw.body, depth);
            try w.writeAll(" while (");
            try printExpr(w, dw.cond, 1);
            try w.writeAll(");\n");
        },
        .forStmt => |f| {
            try writeIndent(w, depth);
            try w.writeAll("for (");
            if (f.init) |ini| {
                switch (ini.*) {
                    .varDecl => |decls| try printVarDecls(w, decls),
                    .expr => |ex| try printExpr(w, ex.e, 1),
                    else => {},
                }
            }
            try w.writeAll("; ");
            if (f.cond) |c| try printExpr(w, c, 1);
            try w.writeAll("; ");
            if (f.step) |st| try printExpr(w, st, 1);
            try w.writeAll(") ");
            try printInlineStmt(w, f.body, depth);
            try w.writeByte('\n');
        },
        .switchStmt => |sw| {
            try writeIndent(w, depth);
            try w.writeAll("switch (");
            try printExpr(w, sw.cond, 1);
            try w.writeAll(") ");
            try printInlineStmt(w, sw.body, depth);
            try w.writeByte('\n');
        },
        .caseStmt => |cs| {
            try writeIndent(w, depth);
            if (cs.value) |v| {
                try w.writeAll("case ");
                try printExpr(w, v, 1);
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
                try printExpr(w, v, 1);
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

// Prints a statement on the same line, used for loop and if bodies.
// Blocks add their own trailing newline so the caller can append else.
fn printInlineStmt(w: *Writer, s: *const ast.Stmt, depth: u32) anyerror!void {
    switch (s.*) {
        .block => |b| {
            try printBlock(w, b, depth);
        },
        .varDecl => |decls| {
            try printVarDecls(w, decls);
            try w.writeByte(';');
        },
        .expr => |ex| {
            try printExpr(w, ex.e, 1);
            try w.writeByte(';');
        },
        .ifStmt => |i| {
            try w.writeAll("if (");
            try printExpr(w, i.cond, 1);
            try w.writeAll(") ");
            try printInlineStmt(w, i.then, depth);
            if (i.else_) |el| {
                try w.writeAll(" else ");
                try printInlineStmt(w, el, depth);
            }
        },
        .whileStmt => |wh| {
            try w.writeAll("while (");
            try printExpr(w, wh.cond, 1);
            try w.writeAll(") ");
            try printInlineStmt(w, wh.body, depth);
        },
        .doWhileStmt => |dw| {
            try w.writeAll("do ");
            try printInlineStmt(w, dw.body, depth);
            try w.writeAll(" while (");
            try printExpr(w, dw.cond, 1);
            try w.writeAll(");");
        },
        .switchStmt => |sw| {
            try w.writeAll("switch (");
            try printExpr(w, sw.cond, 1);
            try w.writeAll(") ");
            try printInlineStmt(w, sw.body, depth);
        },
        .caseStmt => |cs| {
            if (cs.value) |v| {
                try w.writeAll("case ");
                try printExpr(w, v, 1);
                try w.writeAll(":");
            } else {
                try w.writeAll("default:");
            }
        },
        .forStmt => |f| {
            try w.writeAll("for (");
            if (f.init) |ini| {
                switch (ini.*) {
                    .varDecl => |decls| try printVarDecls(w, decls),
                    .expr => |ex| try printExpr(w, ex.e, 1),
                    else => {},
                }
            }
            try w.writeAll("; ");
            if (f.cond) |c| try printExpr(w, c, 1);
            try w.writeAll("; ");
            if (f.step) |st| try printExpr(w, st, 1);
            try w.writeAll(") ");
            try printInlineStmt(w, f.body, depth);
        },
        .returnStmt => |r| {
            try w.writeAll("return");
            if (r.value) |v| {
                try w.writeByte(' ');
                try printExpr(w, v, 1);
            }
            try w.writeByte(';');
        },
        .breakStmt => try w.writeAll("break;"),
        .continueStmt => try w.writeAll("continue;"),
        .staticAssert => try w.writeByte(';'),
        .empty => try w.writeByte(';'),
    }
}

fn printParam(w: *Writer, p: *const ast.Param) anyerror!void {
    try printTypeRef(w, &p.ty);
    if (p.name) |n| {
        try w.writeByte(' ');
        try w.writeAll(n);
    }
    for (p.arrayDims) |d| {
        try w.writeByte('[');
        try printExpr(w, d, 1);
        try w.writeByte(']');
    }
    if (p.attrs.len > 0) {
        try w.writeByte(' ');
        _ = try printAttrs(w, p.attrs);
    }
}

fn printFunction(w: *Writer, f: *const ast.FunctionDecl, depth: u32) anyerror!void {
    try writeIndent(w, depth);
    if (try printAttrs(w, f.attrs)) try w.writeByte(' ');
    switch (f.stage) {
        .vertex => try w.writeAll("vertex "),
        .fragment => try w.writeAll("fragment "),
        .kernel => try w.writeAll("kernel "),
        .none => {},
    }
    try printTypeRef(w, &f.retTy);
    try w.writeByte(' ');
    try w.writeAll(f.name);
    try w.writeByte('(');
    for (f.params, 0..) |*p, idx| {
        if (idx > 0) try w.writeAll(", ");
        try printParam(w, p);
    }
    try w.writeByte(')');
    if (f.body) |body| {
        try w.writeByte(' ');
        switch (body.*) {
            .block => |b| try printBlock(w, b, depth),
            else => try printInlineStmt(w, body, depth),
        }
        try w.writeByte('\n');
    } else {
        try w.writeAll(";\n");
    }
}

fn printStruct(w: *Writer, sd: *const ast.StructDecl, depth: u32) anyerror!void {
    try writeIndent(w, depth);
    if (try printAttrs(w, sd.attrs)) try w.writeByte(' ');
    try w.print("struct {s} {{\n", .{sd.name});
    for (sd.fields) |*f| {
        try writeIndent(w, depth + 1);
        try printTypeRef(w, &f.ty);
        try w.writeByte(' ');
        try w.writeAll(f.name);
        for (f.arrayDims) |d| {
            try w.writeByte('[');
            try printExpr(w, d, 1);
            try w.writeByte(']');
        }
        if (f.attrs.len > 0) {
            try w.writeByte(' ');
            _ = try printAttrs(w, f.attrs);
        }
        try w.writeAll(";\n");
    }
    try writeIndent(w, depth);
    try w.writeAll("};\n");
}

fn printEnum(w: *Writer, ed: *const ast.EnumDecl, depth: u32) anyerror!void {
    try writeIndent(w, depth);
    try w.print("enum {s}", .{ed.name});
    if (ed.underlying) |*ut| {
        try w.writeAll(" : ");
        try printTypeRef(w, ut);
    }
    try w.writeAll(" {\n");
    for (ed.members, 0..) |m, idx| {
        try writeIndent(w, depth + 1);
        try w.writeAll(m.name);
        if (m.value) |v| {
            try w.writeAll(" = ");
            try printExpr(w, v, 1);
        }
        if (idx + 1 < ed.members.len) try w.writeByte(',');
        try w.writeByte('\n');
    }
    try writeIndent(w, depth);
    try w.writeAll("};\n");
}

fn printAlias(w: *Writer, ad: *const ast.AliasDecl, depth: u32) anyerror!void {
    try writeIndent(w, depth);
    try w.writeAll("using ");
    try w.writeAll(ad.name);
    try w.writeAll(" = ");
    try printTypeRef(w, &ad.ty);
    try w.writeAll(";\n");
}

fn isPreludeRaw(text: []const u8) bool {
    const t = std.mem.trimStart(u8, text, " \t");
    if (std.mem.startsWith(u8, t, "#include")) {
        return std.mem.indexOf(u8, t, "metal_stdlib") != null;
    }
    if (std.mem.startsWith(u8, t, "using namespace")) {
        return std.mem.indexOf(u8, t, "metal") != null;
    }
    return false;
}

// Lowers a checked translation unit to Metal Shading Language source.
// The output includes metal_stdlib and the metal namespace prelude.
pub fn generate(alloc: std.mem.Allocator, unit: *const ast.Unit) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("#include <metal_stdlib>\n");
    try w.writeAll("using namespace metal;\n\n");

    var first = true;
    for (unit.decls) |*d| {
        if (d.* == .raw) {
            const txt = std.mem.trim(u8, d.raw.text, " \t\r\n");
            if (isPreludeRaw(txt)) continue;
            if (!first) try w.writeByte('\n');
            try w.writeAll(txt);
            try w.writeByte('\n');
            first = false;
            continue;
        }
        if (!first) try w.writeByte('\n');
        first = false;
        switch (d.*) {
            .struct_ => |*sd| try printStruct(w, sd, 0),
            .func => |*f| try printFunction(w, f, 0),
            .global => |*gv| {
                if (try printAttrs(w, gv.attrs)) try w.writeByte(' ');
                try printTypeRef(w, &gv.ty);
                try w.writeByte(' ');
                try printVarDeclTail(w, gv);
                try w.writeAll(";\n");
            },
            .alias => |*ad| try printAlias(w, ad, 0),
            .enum_ => |*ed| try printEnum(w, ed, 0),
            .static_assert => continue,
            .raw => unreachable,
        }
    }
    var list = aw.toArrayList();
    return list.toOwnedSlice(alloc);
}
