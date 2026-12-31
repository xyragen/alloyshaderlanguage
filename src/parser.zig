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
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");
const types = @import("types.zig");

const Token = lexer.Token;
const Kind = lexer.Kind;

fn isQualifierWord(w: []const u8) bool {
    return std.mem.eql(u8, w, "const") or std.mem.eql(u8, w, "constexpr") or
        std.mem.eql(u8, w, "static") or std.mem.eql(u8, w, "inline") or
        std.mem.eql(u8, w, "volatile") or std.mem.eql(u8, w, "thread") or
        std.mem.eql(u8, w, "threadgroup") or std.mem.eql(u8, w, "device") or
        std.mem.eql(u8, w, "constant");
}

fn isStageWord(w: []const u8) bool {
    return std.mem.eql(u8, w, "vertex") or std.mem.eql(u8, w, "fragment") or std.mem.eql(u8, w, "kernel");
}

fn applyQualifier(w: []const u8, q: *ast.Qualifiers) bool {
    if (std.mem.eql(u8, w, "const")) {
        q.isConst = true;
    } else if (std.mem.eql(u8, w, "constexpr")) {
        q.isConstexpr = true;
        q.isConst = true;
    } else if (std.mem.eql(u8, w, "static")) {
        q.isStatic = true;
    } else if (std.mem.eql(u8, w, "inline")) {
        q.isInline = true;
    } else if (std.mem.eql(u8, w, "volatile")) {
        q.isVolatile = true;
    } else if (std.mem.eql(u8, w, "thread")) {
        q.space = .function;
    } else if (std.mem.eql(u8, w, "threadgroup")) {
        q.space = .workgroup;
    } else if (std.mem.eql(u8, w, "device")) {
        q.space = .storage;
    } else if (std.mem.eql(u8, w, "constant")) {
        q.space = .uniform;
    } else return false;
    return true;
}

fn isBuiltinTypeNameAny(name: []const u8) bool {
    if (types.isBuiltinTypeName(name)) return true;
    return std.mem.eql(u8, name, "vec") or std.mem.eql(u8, name, "mat") or
        std.mem.eql(u8, name, "array") or std.mem.eql(u8, name, "atomic_uint") or
        std.mem.eql(u8, name, "depth2d") or std.mem.eql(u8, name, "auto");
}

const Parser = struct {
    alloc: std.mem.Allocator,
    toks: []Token,
    pos: usize = 0,
    rep: *diag.Reporter,
    knownTypes: std.StringHashMap(void),
    pending_gt: bool = false,

    fn init(alloc: std.mem.Allocator, toks: []Token, rep: *diag.Reporter) Parser {
        return .{
            .alloc = alloc,
            .toks = toks,
            .rep = rep,
            .knownTypes = std.StringHashMap(void).init(alloc),
        };
    }

    fn pendingGtLoc(self: *const Parser) diag.Loc {
        if (self.pos > 0 and self.pos - 1 < self.toks.len) return self.toks[self.pos - 1].loc;
        return self.toks[0].loc;
    }

    fn peek(self: *const Parser) Token {
        return self.peekAt(0);
    }

    fn peekAt(self: *const Parser, n: usize) Token {
        if (self.pending_gt) {
            if (n == 0) return .{ .kind = .gt, .text = ">", .loc = self.pendingGtLoc() };
            const idx = self.pos + n - 1;
            if (idx >= self.toks.len) return self.toks[self.toks.len - 1];
            return self.toks[idx];
        }
        const idx = self.pos + n;
        if (idx >= self.toks.len) return self.toks[self.toks.len - 1];
        return self.toks[idx];
    }

    fn at(self: *const Parser, kind: Kind) bool {
        return self.peek().kind == kind;
    }

    fn atKw(self: *const Parser, word: []const u8) bool {
        const t = self.peek();
        return t.kind == .ident and std.mem.eql(u8, t.text, word);
    }

    fn bump(self: *Parser) Token {
        if (self.pending_gt) {
            self.pending_gt = false;
            return .{ .kind = .gt, .text = ">", .loc = self.pendingGtLoc() };
        }
        const t = self.toks[self.pos];
        if (t.kind != .eof) self.pos += 1;
        return t;
    }

    fn expectTemplateClose(self: *Parser) !void {
        if (self.peek().kind == .shr) {
            _ = self.bump();
            self.pending_gt = true;
            return;
        }
        _ = try self.expect(.gt, "'>'");
    }

    fn eat(self: *Parser, kind: Kind) bool {
        if (self.at(kind)) {
            _ = self.bump();
            return true;
        }
        return false;
    }

    fn expect(self: *Parser, kind: Kind, what: []const u8) !Token {
        if (!self.at(kind)) return self.rep.fail(self.peek().loc, "expected {s} before '{s}'", .{ what, self.peek().text });
        return self.bump();
    }

    fn expectIdent(self: *Parser, what: []const u8) !Token {
        if (self.peek().kind != .ident) return self.rep.fail(self.peek().loc, "expected {s} before '{s}'", .{ what, self.peek().text });
        return self.bump();
    }

    fn expectKw(self: *Parser, word: []const u8) !Token {
        if (!self.atKw(word)) return self.rep.fail(self.peek().loc, "expected '{s}' before '{s}'", .{ word, self.peek().text });
        return self.bump();
    }

    fn isAttrStart(self: *const Parser) bool {
        return self.peek().kind == .lbracket and self.peekAt(1).kind == .lbracket;
    }

    fn isTypeNameTok(self: *const Parser, t: Token) bool {
        if (t.kind != .ident) return false;
        if (isBuiltinTypeNameAny(t.text)) return true;
        return self.knownTypes.contains(t.text);
    }

    fn prescanTypes(self: *Parser) !void {
        var i: usize = 0;
        while (i < self.toks.len) : (i += 1) {
            const t = self.toks[i];
            if (t.kind != .ident) continue;
            if (std.mem.eql(u8, t.text, "struct") or std.mem.eql(u8, t.text, "enum")) {
                if (i + 1 < self.toks.len and self.toks[i + 1].kind == .ident) {
                    try self.knownTypes.put(self.toks[i + 1].text, {});
                }
            } else if (std.mem.eql(u8, t.text, "using")) {
                if (i + 2 < self.toks.len and self.toks[i + 1].kind == .ident and self.toks[i + 2].kind == .assign) {
                    try self.knownTypes.put(self.toks[i + 1].text, {});
                }
            } else if (std.mem.eql(u8, t.text, "typedef")) {
                // name is the identifier before the semicolon
                var j = i + 1;
                var lastIdent: ?[]const u8 = null;
                var depth: u32 = 0;
                while (j < self.toks.len) : (j += 1) {
                    const k = self.toks[j].kind;
                    if (k == .semi and depth == 0) break;
                    if (k == .lt) depth += 1;
                    if (k == .gt and depth > 0) depth -= 1;
                    if (k == .ident and depth == 0) lastIdent = self.toks[j].text;
                }
                if (lastIdent) |n| try self.knownTypes.put(n, {});
            }
        }
    }

    fn parseQualifiers(self: *Parser, q: *ast.Qualifiers) void {
        while (self.peek().kind == .ident and applyQualifier(self.peek().text, q)) {
            _ = self.bump();
        }
    }

    fn parseAttrs(self: *Parser) ![]types.AttrVal {
        var attrs: std.ArrayList(types.AttrVal) = .empty;
        while (self.isAttrStart()) {
            _ = try self.expect(.lbracket, "'['");
            _ = try self.expect(.lbracket, "'['");
            while (true) {
                const nameTok = try self.expectIdent("attribute name");
                var attr = types.AttrVal{ .kind = .none };
                if (self.eat(.lparen)) {
                    // collect argument tokens up to the matching close paren
                    var argBuf: std.ArrayList(u8) = .empty;
                    var parenDepth: u32 = 1;
                    while (parenDepth > 0) {
                        if (self.at(.eof)) return self.rep.fail(nameTok.loc, "unterminated attribute argument", .{});
                        const t = self.bump();
                        if (t.kind == .lparen) {
                            parenDepth += 1;
                            try argBuf.appendSlice(self.alloc, t.text);
                        } else if (t.kind == .rparen) {
                            parenDepth -= 1;
                            if (parenDepth > 0) try argBuf.appendSlice(self.alloc, t.text);
                        } else {
                            try argBuf.appendSlice(self.alloc, t.text);
                        }
                    }
                    const arg = argBuf.items;
                    attr = try self.makeAttr(nameTok, arg);
                } else {
                    attr = try self.makeAttr(nameTok, null);
                }
                try attrs.append(self.alloc, attr);
                if (self.eat(.comma)) continue;
                break;
            }
            _ = try self.expect(.rbracket, "']'");
            _ = try self.expect(.rbracket, "']'");
        }
        return attrs.items;
    }

    fn makeAttr(self: *Parser, nameTok: Token, arg: ?[]const u8) !types.AttrVal {
        const name = nameTok.text;
        var attr = types.AttrVal{ .kind = .none };
        const noArgAttrs = [_]struct { n: []const u8, k: types.AttrKind }{
            .{ .n = "position", .k = .position },
            .{ .n = "point_size", .k = .point_size },
            .{ .n = "stage_in", .k = .stage_in },
            .{ .n = "flat", .k = .flat },
            .{ .n = "vertex_id", .k = .vertex_id },
            .{ .n = "instance_id", .k = .instance_id },
            .{ .n = "vertex_index", .k = .vertex_index },
            .{ .n = "instance_index", .k = .instance_index },
            .{ .n = "thread_position_in_grid", .k = .thread_position_in_grid },
            .{ .n = "threadgroup_position_in_grid", .k = .threadgroup_position_in_grid },
            .{ .n = "thread_position_in_threadgroup", .k = .thread_position_in_threadgroup },
            .{ .n = "threads_per_threadgroup", .k = .threads_per_threadgroup },
            .{ .n = "threadgroups_per_grid", .k = .threadgroups_per_grid },
            .{ .n = "thread_index_in_threadgroup", .k = .thread_index_in_threadgroup },
            .{ .n = "thread_index_in_simdgroup", .k = .thread_index_in_simdgroup },
            .{ .n = "threads_per_simdgroup", .k = .threads_per_simdgroup },
            .{ .n = "simdgroup_index_in_threadgroup", .k = .simdgroup_index_in_threadgroup },
            .{ .n = "front_facing", .k = .front_facing },
            .{ .n = "sample_id", .k = .sample_id },
            .{ .n = "vertex", .k = .vertex },
            .{ .n = "fragment", .k = .fragment },
            .{ .n = "kernel", .k = .kernel },
        };
        for (noArgAttrs) |a| {
            if (std.mem.eql(u8, name, a.n)) {
                attr.kind = a.k;
                return attr;
            }
        }
        if (std.mem.eql(u8, name, "buffer") or std.mem.eql(u8, name, "texture") or
            std.mem.eql(u8, name, "sampler") or std.mem.eql(u8, name, "attribute") or
            std.mem.eql(u8, name, "color"))
        {
            attr.kind = if (std.mem.eql(u8, name, "buffer")) .buffer else if (std.mem.eql(u8, name, "texture")) .texture else if (std.mem.eql(u8, name, "sampler")) .sampler else if (std.mem.eql(u8, name, "attribute")) .attribute else .color;
            const a = arg orelse return self.rep.fail(nameTok.loc, "attribute [[{s}]] needs an index", .{name});
            attr.idx = parseIndex(a) orelse return self.rep.fail(nameTok.loc, "invalid index '{s}' in [[{s}]]", .{ a, name });
            return attr;
        }
        if (std.mem.eql(u8, name, "user") or std.mem.eql(u8, name, "depth")) {
            attr.kind = if (std.mem.eql(u8, name, "user")) .user else .depth;
            const a = arg orelse return self.rep.fail(nameTok.loc, "attribute [[{s}]] needs a name", .{name});
            attr.name = a;
            return attr;
        }
        if (std.mem.eql(u8, name, "max_total_threads_per_threadgroup")) {
            attr.kind = .max_total_threads_per_threadgroup;
            if (arg) |a| attr.idx = parseIndex(a) orelse return self.rep.fail(nameTok.loc, "invalid index '{s}' in [[{s}]]", .{ a, name });
            return attr;
        }
        return self.rep.fail(nameTok.loc, "unknown attribute '[[{s}]]'", .{name});
    }

    fn parseIndex(text: []const u8) ?u32 {
        var end = text.len;
        while (end > 0 and !(text[end - 1] >= '0' and text[end - 1] <= '9')) end -= 1;
        if (end == 0) return null;
        var start = end;
        while (start > 0 and text[start - 1] >= '0' and text[start - 1] <= '9') start -= 1;
        return std.fmt.parseInt(u32, text[start..end], 10) catch null;
    }

    fn parseQualifiedName(self: *Parser) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        const first = try self.expectIdent("name");
        try buf.appendSlice(self.alloc, first.text);
        while (self.at(.colonColon)) {
            _ = self.bump();
            const next = try self.expectIdent("name");
            try buf.appendSlice(self.alloc, "::");
            try buf.appendSlice(self.alloc, next.text);
        }
        return buf.items;
    }

    fn parseTypeRef(self: *Parser, quals: ast.Qualifiers) !ast.TypeRef {
        const startTok = self.peek();
        if (startTok.kind != .ident) return self.rep.fail(startTok.loc, "expected type name before '{s}'", .{startTok.text});
        _ = self.bump();
        var ty = ast.TypeRef{ .loc = startTok.loc, .quals = quals, .base = startTok.text };
        if (self.at(.lt)) {
            _ = self.bump();
            var targs: std.ArrayList(ast.TemplateArg) = .empty;
            while (true) {
                if (self.at(.gt)) break;
                const t = self.peek();
                if (t.kind == .number or t.kind == .minus or t.kind == .plus or t.kind == .lparen) {
                    const e = try self.parseTemplateExpr();
                    try targs.append(self.alloc, .{ .expr = e });
                } else if (t.kind == .ident and self.peekAt(1).kind == .colonColon) {
                    const qn = try self.parseQualifiedName();
                    try targs.append(self.alloc, .{ .name = qn });
                } else if (t.kind == .ident) {
                    var subQuals = ast.Qualifiers{};
                    self.parseQualifiers(&subQuals);
                    const sub = try self.parseTypeRef(subQuals);
                    try targs.append(self.alloc, .{ .ty = sub });
                } else {
                    return self.rep.fail(t.loc, "invalid template argument '{s}'", .{t.text});
                }
                if (self.eat(.comma)) continue;
                break;
            }
            try self.expectTemplateClose();
            ty.templateArgs = targs.items;
        }
        while (true) {
            if (self.eat(.star)) {
                ty.ptrDepth += 1;
                continue;
            }
            if (self.eat(.amp)) {
                ty.isRef = true;
                continue;
            }
            if (self.peek().kind == .ident and applyQualifier(self.peek().text, &ty.quals)) {
                _ = self.bump();
                continue;
            }
            break;
        }
        return ty;
    }

    fn parseTemplateExpr(self: *Parser) anyerror!*ast.Expr {
        return self.parseTemplateBinary(1);
    }

    fn parseTemplateBinary(self: *Parser, minPrec: u8) anyerror!*ast.Expr {
        var lhs = try self.parseTemplateUnary();
        while (true) {
            const k = self.peek().kind;
            const info: ?struct { op: ast.BinaryOp, prec: u8 } = switch (k) {
                .pipe => .{ .op = .bitOr, .prec = 1 },
                .amp => .{ .op = .bitAnd, .prec = 2 },
                .caret => .{ .op = .bitXor, .prec = 2 },
                .shl => .{ .op = .shl, .prec = 3 },
                .plus => .{ .op = .add, .prec = 4 },
                .minus => .{ .op = .sub, .prec = 4 },
                .star => .{ .op = .mul, .prec = 5 },
                .slash => .{ .op = .div, .prec = 5 },
                .percent => .{ .op = .mod, .prec = 5 },
                else => null,
            };
            const bi = info orelse break;
            if (bi.prec < minPrec) break;
            _ = self.bump();
            const rhs = try self.parseTemplateBinary(bi.prec + 1);
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .binary = .{ .loc = lhs.getLoc(), .op = bi.op, .lhs = lhs, .rhs = rhs } };
            lhs = node;
        }
        return lhs;
    }

    fn parseTemplateUnary(self: *Parser) anyerror!*ast.Expr {
        const t = self.peek();
        if (t.kind == .minus or t.kind == .plus or t.kind == .tilde or t.kind == .bang) {
            _ = self.bump();
            const op: ast.UnaryOp = switch (t.kind) {
                .minus => .neg,
                .plus => .plus,
                .tilde => .bitNot,
                else => .logicalNot,
            };
            const operand = try self.parseTemplateUnary();
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .unary = .{ .loc = t.loc, .op = op, .operand = operand } };
            return node;
        }
        if (t.kind == .lparen) {
            _ = self.bump();
            const e = try self.parseTemplateExpr();
            _ = try self.expect(.rparen, "')'");
            return e;
        }
        if (t.kind == .number) {
            _ = self.bump();
            const node = try self.alloc.create(ast.Expr);
            const isFloat = isFloatLiteral(t.text);
            node.* = if (isFloat) .{ .floatLit = .{ .loc = t.loc, .text = t.text } } else .{ .intLit = .{ .loc = t.loc, .text = t.text } };
            return node;
        }
        if (t.kind == .ident) {
            _ = self.bump();
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .ident = .{ .loc = t.loc, .name = t.text } };
            return node;
        }
        return self.rep.fail(t.loc, "invalid template expression", .{});
    }

    fn parseArrayDims(self: *Parser) ![]*ast.Expr {
        var dims: std.ArrayList(*ast.Expr) = .empty;
        while (self.at(.lbracket) and self.peekAt(1).kind != .lbracket) {
            _ = self.bump();
            const e = try self.parseExpr();
            _ = try self.expect(.rbracket, "']'");
            try dims.append(self.alloc, e);
        }
        return dims.items;
    }

    fn parseInitializer(self: *Parser) anyerror!*ast.Expr {
        if (self.at(.lbrace)) return self.parseInitList();
        return self.parseAssignment();
    }

    fn parseInitList(self: *Parser) anyerror!*ast.Expr {
        const start = try self.expect(.lbrace, "'{'");
        var elems: std.ArrayList(*ast.Expr) = .empty;
        while (!self.at(.rbrace)) {
            if (self.at(.eof)) return self.rep.fail(start.loc, "unterminated initializer list", .{});
            const e = try self.parseInitializer();
            try elems.append(self.alloc, e);
            if (self.eat(.comma)) continue;
            break;
        }
        _ = try self.expect(.rbrace, "'}'");
        const node = try self.alloc.create(ast.Expr);
        node.* = .{ .initList = .{ .loc = start.loc, .elems = elems.items } };
        return node;
    }

    fn parseParamList(self: *Parser) ![]ast.Param {
        var params: std.ArrayList(ast.Param) = .empty;
        _ = try self.expect(.lparen, "'('");
        if (self.eat(.rparen)) return params.items;
        while (true) {
            var attrs: std.ArrayList(types.AttrVal) = .empty;
            var quals = ast.Qualifiers{};
            while (true) {
                if (self.isAttrStart()) {
                    const a = try self.parseAttrs();
                    try attrs.appendSlice(self.alloc, a);
                    continue;
                }
                if (self.peek().kind == .ident and isQualifierWord(self.peek().text)) {
                    _ = applyQualifier(self.bump().text, &quals);
                    continue;
                }
                break;
            }
            const loc = self.peek().loc;
            const ty = try self.parseTypeRef(quals);
            if (ty.base.len == 0) return self.rep.fail(loc, "expected parameter type", .{});
            var name: ?[]const u8 = null;
            var nameLoc = loc;
            if (self.peek().kind == .ident) {
                const nt = self.bump();
                name = nt.text;
                nameLoc = nt.loc;
            }
            const dims = try self.parseArrayDims();
            // attributes may also come after the declarator
            if (self.isAttrStart()) {
                const a = try self.parseAttrs();
                try attrs.appendSlice(self.alloc, a);
            }
            const isVoidSingle = params.items.len == 0 and name == null and std.mem.eql(u8, ty.base, "void") and ty.ptrDepth == 0 and !ty.isRef and dims.len == 0;
            if (!isVoidSingle) {
                try params.append(self.alloc, .{
                    .loc = loc,
                    .attrs = attrs.items,
                    .quals = quals,
                    .ty = ty,
                    .name = name,
                    .nameLoc = nameLoc,
                    .arrayDims = dims,
                });
            }
            if (self.eat(.comma)) continue;
            break;
        }
        _ = try self.expect(.rparen, "')'");
        return params.items;
    }

    fn parseDirectInit(self: *Parser, loc: diag.Loc, typeName: []const u8) anyerror!*ast.Expr {
        _ = try self.expect(.lparen, "'('");
        var args: std.ArrayList(*ast.Expr) = .empty;
        if (!self.at(.rparen)) {
            while (true) {
                try args.append(self.alloc, try self.parseAssignment());
                if (self.eat(.comma)) continue;
                break;
            }
        }
        _ = try self.expect(.rparen, "')'");
        const callee = try self.alloc.create(ast.Expr);
        callee.* = .{ .ident = .{ .loc = loc, .name = typeName } };
        const node = try self.alloc.create(ast.Expr);
        node.* = .{ .call = .{ .loc = loc, .callee = callee, .args = args.items } };
        return node;
    }

    fn makeVarDecl(self: *Parser, attrs: []types.AttrVal, quals: ast.Qualifiers, ty: ast.TypeRef) !*ast.VarDecl {
        const nameTok = try self.expectIdent("variable name");
        const dims = try self.parseArrayDims();
        var initExpr: ?*ast.Expr = null;
        if (self.eat(.assign)) {
            initExpr = try self.parseInitializer();
        } else if (self.at(.lparen)) {
            initExpr = try self.parseDirectInit(nameTok.loc, ty.base);
        }
        const v = try self.alloc.create(ast.VarDecl);
        v.* = .{
            .loc = nameTok.loc,
            .attrs = attrs,
            .quals = quals,
            .ty = ty,
            .name = nameTok.text,
            .nameLoc = nameTok.loc,
            .arrayDims = dims,
            .init = initExpr,
        };
        return v;
    }

    fn looksLikeDirectInit(self: *const Parser, ty: ast.TypeRef) bool {
        if (!self.at(.lparen) or ty.ptrDepth != 0 or ty.isRef) return false;
        const t1 = self.peekAt(1);
        var maybe = false;
        switch (t1.kind) {
            .number, .string, .lbrace, .minus, .plus, .bang, .tilde => maybe = true,
            .ident => {
                if (self.peekAt(2).kind == .colonColon) {
                    maybe = true;
                } else if (std.mem.eql(u8, ty.base, "sampler")) {
                    maybe = !(isQualifierWord(t1.text) or self.isTypeNameTok(t1) or std.mem.eql(u8, t1.text, "sampler"));
                }
            },
            else => return false,
        }
        if (!maybe) return false;
        // A direct initialized global ends with ';'. A function definition has a body.
        var j: usize = 1;
        var depth: u32 = 0;
        var guard: u32 = 0;
        while (guard < 256) : (guard += 1) {
            const k = self.peekAt(j).kind;
            if (k == .eof) return false;
            if (k == .lparen) {
                depth += 1;
            } else if (k == .rparen) {
                if (depth == 0) return self.peekAt(j + 1).kind == .semi;
                depth -= 1;
            }
            j += 1;
        }
        return false;
    }

    fn isDeclStart(self: *const Parser) bool {
        if (self.isAttrStart()) return true;
        const t = self.peek();
        if (t.kind != .ident) return false;
        if (isQualifierWord(t.text)) return true;
        if (self.isTypeNameTok(t)) {
            const n = self.peekAt(1);
            if (n.kind == .lparen) return false;
            return true;
        }
        return false;
    }

    fn parseLocalDecl(self: *Parser) !*ast.Stmt {
        var attrs: std.ArrayList(types.AttrVal) = .empty;
        var quals = ast.Qualifiers{};
        while (true) {
            if (self.isAttrStart()) {
                const a = try self.parseAttrs();
                try attrs.appendSlice(self.alloc, a);
                continue;
            }
            if (self.peek().kind == .ident and isQualifierWord(self.peek().text)) {
                _ = applyQualifier(self.bump().text, &quals);
                continue;
            }
            break;
        }
        const ty = try self.parseTypeRef(quals);
        var decls: std.ArrayList(*ast.VarDecl) = .empty;
        while (true) {
            try decls.append(self.alloc, try self.makeVarDecl(attrs.items, quals, ty));
            if (self.eat(.comma)) continue;
            break;
        }
        const stmt = try self.alloc.create(ast.Stmt);
        stmt.* = .{ .varDecl = decls.items };
        return stmt;
    }

    fn parseStmt(self: *Parser) anyerror!*ast.Stmt {
        const t = self.peek();
        if (t.kind == .lbrace) {
            _ = self.bump();
            var stmts: std.ArrayList(*ast.Stmt) = .empty;
            while (!self.at(.rbrace)) {
                if (self.at(.eof)) return self.rep.fail(t.loc, "unterminated block", .{});
                try stmts.append(self.alloc, try self.parseStmt());
            }
            _ = self.bump();
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .block = .{ .loc = t.loc, .stmts = stmts.items } };
            return stmt;
        }
        if (self.atKw("if")) {
            _ = self.bump();
            _ = try self.expect(.lparen, "'('");
            const cond = try self.parseExpr();
            _ = try self.expect(.rparen, "')'");
            const thenS = try self.parseStmt();
            var elseS: ?*ast.Stmt = null;
            if (self.atKw("else")) {
                _ = self.bump();
                elseS = try self.parseStmt();
            }
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .ifStmt = .{ .loc = t.loc, .cond = cond, .then = thenS, .else_ = elseS } };
            return stmt;
        }
        if (self.atKw("for")) {
            _ = self.bump();
            _ = try self.expect(.lparen, "'('");
            var initStmt: ?*ast.Stmt = null;
            if (!self.at(.semi)) {
                if (self.isDeclStart()) {
                    initStmt = try self.parseLocalDecl();
                } else {
                    const e = try self.parseExpr();
                    const es = try self.alloc.create(ast.Stmt);
                    es.* = .{ .expr = .{ .loc = e.getLoc(), .e = e } };
                    initStmt = es;
                }
            }
            _ = try self.expect(.semi, "';'");
            var cond: ?*ast.Expr = null;
            if (!self.at(.semi)) cond = try self.parseExpr();
            _ = try self.expect(.semi, "';'");
            var step: ?*ast.Expr = null;
            if (!self.at(.rparen)) step = try self.parseExpr();
            _ = try self.expect(.rparen, "')'");
            const body = try self.parseStmt();
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .forStmt = .{ .loc = t.loc, .init = initStmt, .cond = cond, .step = step, .body = body } };
            return stmt;
        }
        if (self.atKw("while")) {
            _ = self.bump();
            _ = try self.expect(.lparen, "'('");
            const cond = try self.parseExpr();
            _ = try self.expect(.rparen, "')'");
            const body = try self.parseStmt();
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .whileStmt = .{ .loc = t.loc, .cond = cond, .body = body } };
            return stmt;
        }
        if (self.atKw("do")) {
            _ = self.bump();
            const body = try self.parseStmt();
            _ = try self.expectKw("while");
            _ = try self.expect(.lparen, "'('");
            const cond = try self.parseExpr();
            _ = try self.expect(.rparen, "')'");
            _ = try self.expect(.semi, "';'");
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .doWhileStmt = .{ .loc = t.loc, .body = body, .cond = cond } };
            return stmt;
        }
        if (self.atKw("switch")) {
            _ = self.bump();
            _ = try self.expect(.lparen, "'('");
            const cond = try self.parseExpr();
            _ = try self.expect(.rparen, "')'");
            const body = try self.parseStmt();
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .switchStmt = .{ .loc = t.loc, .cond = cond, .body = body } };
            return stmt;
        }
        if (self.atKw("case")) {
            _ = self.bump();
            const value = try self.parseConditional();
            _ = try self.expect(.colon, "':'");
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .caseStmt = .{ .loc = t.loc, .value = value } };
            return stmt;
        }
        if (self.atKw("default")) {
            _ = self.bump();
            _ = try self.expect(.colon, "':'");
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .caseStmt = .{ .loc = t.loc, .value = null } };
            return stmt;
        }
        if (self.atKw("return")) {
            _ = self.bump();
            var value: ?*ast.Expr = null;
            if (!self.at(.semi)) value = try self.parseExpr();
            _ = try self.expect(.semi, "';'");
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .returnStmt = .{ .loc = t.loc, .value = value } };
            return stmt;
        }
        if (self.atKw("break")) {
            _ = self.bump();
            _ = try self.expect(.semi, "';'");
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .breakStmt = .{ .loc = t.loc } };
            return stmt;
        }
        if (self.atKw("continue")) {
            _ = self.bump();
            _ = try self.expect(.semi, "';'");
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .continueStmt = .{ .loc = t.loc } };
            return stmt;
        }
        if (self.atKw("static_assert")) {
            const sa = try self.parseStaticAssert();
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .staticAssert = sa };
            return stmt;
        }
        if (self.at(.semi)) {
            _ = self.bump();
            const stmt = try self.alloc.create(ast.Stmt);
            stmt.* = .{ .empty = .{ .loc = t.loc } };
            return stmt;
        }
        if (self.isDeclStart()) {
            const stmt = try self.parseLocalDecl();
            _ = try self.expect(.semi, "';'");
            return stmt;
        }
        const e = try self.parseExpr();
        _ = try self.expect(.semi, "';'");
        const stmt = try self.alloc.create(ast.Stmt);
        stmt.* = .{ .expr = .{ .loc = t.loc, .e = e } };
        return stmt;
    }

    fn binaryInfo(kind: Kind) ?struct { op: ast.BinaryOp, prec: u8 } {
        return switch (kind) {
            .orOr => .{ .op = .logicalOr, .prec = 1 },
            .andAnd => .{ .op = .logicalAnd, .prec = 2 },
            .pipe => .{ .op = .bitOr, .prec = 3 },
            .caret => .{ .op = .bitXor, .prec = 4 },
            .amp => .{ .op = .bitAnd, .prec = 5 },
            .eq => .{ .op = .eq, .prec = 6 },
            .ne => .{ .op = .ne, .prec = 6 },
            .lt => .{ .op = .lt, .prec = 7 },
            .gt => .{ .op = .gt, .prec = 7 },
            .le => .{ .op = .le, .prec = 7 },
            .ge => .{ .op = .ge, .prec = 7 },
            .shl => .{ .op = .shl, .prec = 8 },
            .shr => .{ .op = .shr, .prec = 8 },
            .plus => .{ .op = .add, .prec = 9 },
            .minus => .{ .op = .sub, .prec = 9 },
            .star => .{ .op = .mul, .prec = 10 },
            .slash => .{ .op = .div, .prec = 10 },
            .percent => .{ .op = .mod, .prec = 10 },
            else => null,
        };
    }

    fn assignInfo(kind: Kind) ?ast.AssignOp {
        return switch (kind) {
            .assign => .assign,
            .plusAssign => .add,
            .minusAssign => .sub,
            .starAssign => .mul,
            .slashAssign => .div,
            .percentAssign => .mod,
            .shlAssign => .shl,
            .shrAssign => .shr,
            .ampAssign => .bitAnd,
            .pipeAssign => .bitOr,
            .caretAssign => .bitXor,
            else => null,
        };
    }

    fn parseExpr(self: *Parser) anyerror!*ast.Expr {
        return self.parseAssignment();
    }

    fn parseAssignment(self: *Parser) anyerror!*ast.Expr {
        const lhs = try self.parseConditional();
        if (assignInfo(self.peek().kind)) |op| {
            const t = self.bump();
            const rhs = try self.parseAssignment();
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .assign = .{ .loc = t.loc, .op = op, .lhs = lhs, .rhs = rhs } };
            return node;
        }
        return lhs;
    }

    fn parseConditional(self: *Parser) anyerror!*ast.Expr {
        const cond = try self.parseBinary(1);
        if (self.at(.question)) {
            const t = self.bump();
            const thenE = try self.parseExpr();
            _ = try self.expect(.colon, "':'");
            const elseE = try self.parseConditional();
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .ternary = .{ .loc = t.loc, .cond = cond, .then = thenE, .else_ = elseE } };
            return node;
        }
        return cond;
    }

    fn parseBinary(self: *Parser, minPrec: u8) anyerror!*ast.Expr {
        var lhs = try self.parseUnary();
        while (true) {
            const info = binaryInfo(self.peek().kind) orelse break;
            if (info.prec < minPrec) break;
            const t = self.bump();
            const rhs = try self.parseBinary(info.prec + 1);
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .binary = .{ .loc = t.loc, .op = info.op, .lhs = lhs, .rhs = rhs } };
            lhs = node;
        }
        return lhs;
    }

    fn looksLikeCast(self: *const Parser) bool {
        if (!self.at(.lparen)) return false;
        const first = self.peekAt(1);
        if (!self.isTypeNameTok(first)) return false;
        var j: usize = 2;
        var guard: u32 = 0;
        while (guard < 32) : (guard += 1) {
            const t = self.peekAt(j);
            if (t.kind == .rparen) return true;
            if (t.kind == .star or t.kind == .amp or t.kind == .lt or t.kind == .gt or
                t.kind == .comma or t.kind == .number or t.kind == .colonColon)
            {
                j += 1;
                continue;
            }
            if (t.kind == .ident and (isQualifierWord(t.text) or self.isTypeNameTok(t))) {
                j += 1;
                continue;
            }
            return false;
        }
        return false;
    }

    fn parseUnary(self: *Parser) anyerror!*ast.Expr {
        const t = self.peek();
        if (self.looksLikeCast()) {
            _ = self.bump();
            var quals = ast.Qualifiers{};
            self.parseQualifiers(&quals);
            const ty = try self.parseTypeRef(quals);
            _ = try self.expect(.rparen, "')'");
            const operand = try self.parseUnary();
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .cast = .{ .loc = t.loc, .ty = ty, .operand = operand } };
            return node;
        }
        const prefixOp: ?ast.UnaryOp = switch (t.kind) {
            .minus => .neg,
            .plus => .plus,
            .bang => .logicalNot,
            .tilde => .bitNot,
            .star => .deref,
            .amp => .addrOf,
            .plusPlus => .preInc,
            .minusMinus => .preDec,
            else => null,
        };
        if (prefixOp) |op| {
            _ = self.bump();
            const operand = try self.parseUnary();
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .unary = .{ .loc = t.loc, .op = op, .operand = operand } };
            return node;
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *Parser) anyerror!*ast.Expr {
        var base = try self.parsePrimary();
        while (true) {
            if (self.at(.lparen)) {
                const t = self.bump();
                var args: std.ArrayList(*ast.Expr) = .empty;
                if (!self.at(.rparen)) {
                    while (true) {
                        try args.append(self.alloc, try self.parseAssignment());
                        if (self.eat(.comma)) continue;
                        break;
                    }
                }
                _ = try self.expect(.rparen, "')'");
                const node = try self.alloc.create(ast.Expr);
                node.* = .{ .call = .{ .loc = t.loc, .callee = base, .args = args.items } };
                base = node;
                continue;
            }
            if (self.at(.lbrace) and base.* == .ident) {
                const t = self.bump();
                var args: std.ArrayList(*ast.Expr) = .empty;
                while (!self.at(.rbrace)) {
                    if (self.at(.eof)) return self.rep.fail(t.loc, "unterminated brace initializer", .{});
                    try args.append(self.alloc, try self.parseInitializer());
                    if (self.eat(.comma)) continue;
                    break;
                }
                _ = try self.expect(.rbrace, "'}'");
                const node = try self.alloc.create(ast.Expr);
                node.* = .{ .call = .{ .loc = t.loc, .callee = base, .args = args.items } };
                base = node;
                continue;
            }
            if (self.at(.lbracket)) {
                const t = self.bump();
                const idx = try self.parseExpr();
                _ = try self.expect(.rbracket, "']'");
                const node = try self.alloc.create(ast.Expr);
                node.* = .{ .index = .{ .loc = t.loc, .base = base, .idx = idx } };
                base = node;
                continue;
            }
            if (self.at(.dot) or self.at(.arrow)) {
                const arrow = self.at(.arrow);
                _ = self.bump();
                const mt = try self.expectIdent("member name");
                const node = try self.alloc.create(ast.Expr);
                node.* = .{ .member = .{ .loc = mt.loc, .base = base, .name = mt.text, .is_arrow = arrow } };
                base = node;
                continue;
            }
            if (self.at(.plusPlus) or self.at(.minusMinus)) {
                const t = self.bump();
                const node = try self.alloc.create(ast.Expr);
                node.* = .{ .unary = .{ .loc = t.loc, .op = if (t.kind == .plusPlus) .postInc else .postDec, .operand = base } };
                base = node;
                continue;
            }
            break;
        }
        return base;
    }

    fn parsePrimary(self: *Parser) anyerror!*ast.Expr {
        const t = self.peek();
        if (t.kind == .number) {
            _ = self.bump();
            const node = try self.alloc.create(ast.Expr);
            if (isFloatLiteral(t.text)) {
                node.* = .{ .floatLit = .{ .loc = t.loc, .text = t.text } };
            } else {
                node.* = .{ .intLit = .{ .loc = t.loc, .text = t.text } };
            }
            return node;
        }
        if (t.kind == .string) {
            _ = self.bump();
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .stringLit = .{ .loc = t.loc, .text = t.text } };
            return node;
        }
        if (t.kind == .char) {
            _ = self.bump();
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .charLit = .{ .loc = t.loc, .text = t.text } };
            return node;
        }
        if (t.kind == .ident and std.mem.eql(u8, t.text, "sizeof")) {
            _ = self.bump();
            _ = try self.expect(.lparen, "'('");
            const q = ast.Qualifiers{};
            const ty = try self.parseTypeRef(q);
            _ = try self.expect(.rparen, "')'");
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .sizeofType = .{ .loc = t.loc, .ty = ty } };
            return node;
        }
        if (t.kind == .ident and (std.mem.eql(u8, t.text, "static_cast") or std.mem.eql(u8, t.text, "reinterpret_cast") or std.mem.eql(u8, t.text, "const_cast") or std.mem.eql(u8, t.text, "as_type"))) {
            const isBitcast = std.mem.eql(u8, t.text, "as_type");
            _ = self.bump();
            _ = try self.expect(.lt, "'<'");
            var quals = ast.Qualifiers{};
            self.parseQualifiers(&quals);
            const ty = try self.parseTypeRef(quals);
            _ = try self.expect(.gt, "'>'");
            _ = try self.expect(.lparen, "'('");
            const operand = try self.parseExpr();
            _ = try self.expect(.rparen, "')'");
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .cast = .{ .loc = t.loc, .ty = ty, .operand = operand, .is_bitcast = isBitcast } };
            return node;
        }
        if (t.kind == .ident) {
            _ = self.bump();
            if (std.mem.eql(u8, t.text, "true") or std.mem.eql(u8, t.text, "false")) {
                const node = try self.alloc.create(ast.Expr);
                node.* = .{ .boolLit = .{ .loc = t.loc, .value = std.mem.eql(u8, t.text, "true") } };
                return node;
            }
            if (self.at(.colonColon)) {
                var buf: std.ArrayList(u8) = .empty;
                try buf.appendSlice(self.alloc, t.text);
                while (self.at(.colonColon)) {
                    _ = self.bump();
                    const next = try self.expectIdent("name");
                    try buf.appendSlice(self.alloc, "::");
                    try buf.appendSlice(self.alloc, next.text);
                }
                const node = try self.alloc.create(ast.Expr);
                node.* = .{ .ident = .{ .loc = t.loc, .name = buf.items } };
                return node;
            }
            const node = try self.alloc.create(ast.Expr);
            node.* = .{ .ident = .{ .loc = t.loc, .name = t.text } };
            return node;
        }
        if (t.kind == .lparen) {
            _ = self.bump();
            const e = try self.parseExpr();
            _ = try self.expect(.rparen, "')'");
            return e;
        }
        if (t.kind == .lbrace) return self.parseInitList();
        return self.rep.fail(t.loc, "expected expression before '{s}'", .{t.text});
    }

    fn parseStaticAssert(self: *Parser) !ast.StaticAssert {
        const t = try self.expectKw("static_assert");
        _ = try self.expect(.lparen, "'('");
        const cond = try self.parseAssignment();
        _ = try self.expect(.comma, "','");
        const msgTok = self.peek();
        if (msgTok.kind != .string) return self.rep.fail(msgTok.loc, "static_assert needs a string message", .{});
        _ = self.bump();
        _ = try self.expect(.rparen, "')'");
        _ = try self.expect(.semi, "';'");
        return .{ .loc = t.loc, .cond = cond, .msg = msgTok.text };
    }

    const Prefix = struct {
        attrs: []types.AttrVal,
        quals: ast.Qualifiers,
        stage: types.Stage,
    };

    fn parseTopPrefix(self: *Parser) !Prefix {
        var attrs: std.ArrayList(types.AttrVal) = .empty;
        var quals = ast.Qualifiers{};
        var stage: types.Stage = .none;
        while (true) {
            if (self.isAttrStart()) {
                const a = try self.parseAttrs();
                try attrs.appendSlice(self.alloc, a);
                continue;
            }
            const t = self.peek();
            if (t.kind == .ident and isStageWord(t.text)) {
                if (std.mem.eql(u8, t.text, "vertex")) stage = .vertex;
                if (std.mem.eql(u8, t.text, "fragment")) stage = .fragment;
                if (std.mem.eql(u8, t.text, "kernel")) stage = .kernel;
                _ = self.bump();
                continue;
            }
            if (t.kind == .ident and isQualifierWord(t.text)) {
                _ = applyQualifier(self.bump().text, &quals);
                continue;
            }
            break;
        }
        return .{ .attrs = attrs.items, .quals = quals, .stage = stage };
    }

    fn stageFromAttrs(attrs: []const types.AttrVal, current: types.Stage) types.Stage {
        if (current != .none) return current;
        for (attrs) |a| {
            if (a.kind == .vertex) return .vertex;
            if (a.kind == .fragment) return .fragment;
            if (a.kind == .kernel) return .kernel;
        }
        return .none;
    }

    fn parseTopLevel(self: *Parser, decls: *std.ArrayList(ast.TopDecl)) !void {
        if (self.at(.eof)) return;
        if (self.at(.rawLine)) {
            const t = self.bump();
            try decls.append(self.alloc, .{ .raw = .{ .loc = t.loc, .text = t.text } });
            return;
        }
        if (self.atKw("static_assert")) {
            const sa = try self.parseStaticAssert();
            try decls.append(self.alloc, .{ .static_assert = sa });
            return;
        }
        const prefix = try self.parseTopPrefix();

        if (self.atKw("using")) {
            const usingTok = self.bump();
            if (self.atKw("namespace")) {
                _ = self.bump();
                const qn = try self.parseQualifiedName();
                _ = try self.expect(.semi, "';'");
                const text = try std.fmt.allocPrint(self.alloc, "using namespace {s};", .{qn});
                try decls.append(self.alloc, .{ .raw = .{ .loc = usingTok.loc, .text = text } });
                return;
            }
            const nameTok = try self.expectIdent("alias name");
            _ = try self.expect(.assign, "'='");
            const ty = try self.parseTypeRef(.{});
            _ = try self.expect(.semi, "';'");
            try self.knownTypes.put(nameTok.text, {});
            try decls.append(self.alloc, .{ .alias = .{ .loc = nameTok.loc, .name = nameTok.text, .nameLoc = nameTok.loc, .ty = ty } });
            return;
        }
        if (self.atKw("typedef")) {
            _ = self.bump();
            const ty = try self.parseTypeRef(.{});
            const nameTok = try self.expectIdent("typedef name");
            _ = try self.expect(.semi, "';'");
            try self.knownTypes.put(nameTok.text, {});
            try decls.append(self.alloc, .{ .alias = .{ .loc = nameTok.loc, .name = nameTok.text, .nameLoc = nameTok.loc, .ty = ty } });
            return;
        }
        if (self.atKw("enum")) {
            const startTok = self.bump();
            if (self.atKw("class") or self.atKw("struct")) _ = self.bump();
            const nameTok = try self.expectIdent("enum name");
            try self.knownTypes.put(nameTok.text, {});
            var underlying: ?ast.TypeRef = null;
            if (self.eat(.colon)) {
                const q = ast.Qualifiers{};
                underlying = try self.parseTypeRef(q);
            }
            _ = try self.expect(.lbrace, "'{'");
            var members: std.ArrayList(ast.EnumMember) = .empty;
            while (!self.at(.rbrace)) {
                const mt = try self.expectIdent("enumerator name");
                var value: ?*ast.Expr = null;
                if (self.eat(.assign)) value = try self.parseAssignment();
                try members.append(self.alloc, .{ .loc = mt.loc, .name = mt.text, .value = value });
                if (self.eat(.comma)) continue;
                break;
            }
            _ = try self.expect(.rbrace, "'}'");
            _ = try self.expect(.semi, "';'");
            try decls.append(self.alloc, .{ .enum_ = .{ .loc = startTok.loc, .name = nameTok.text, .nameLoc = nameTok.loc, .underlying = underlying, .members = members.items } });
            return;
        }
        if (self.atKw("struct")) {
            const startTok = self.bump();
            const nameTok = try self.expectIdent("struct name");
            try self.knownTypes.put(nameTok.text, {});
            _ = try self.expect(.lbrace, "'{'");
            var fields: std.ArrayList(ast.FieldDecl) = .empty;
            while (!self.at(.rbrace)) {
                var fattrs: std.ArrayList(types.AttrVal) = .empty;
                var fquals = ast.Qualifiers{};
                while (true) {
                    if (self.isAttrStart()) {
                        const a = try self.parseAttrs();
                        try fattrs.appendSlice(self.alloc, a);
                        continue;
                    }
                    if (self.peek().kind == .ident and isQualifierWord(self.peek().text)) {
                        _ = applyQualifier(self.bump().text, &fquals);
                        continue;
                    }
                    break;
                }
                const ty = try self.parseTypeRef(fquals);
                while (true) {
                    const ft = try self.expectIdent("field name");
                    const dims = try self.parseArrayDims();
                    if (self.isAttrStart()) {
                        const a = try self.parseAttrs();
                        try fattrs.appendSlice(self.alloc, a);
                    }
                    try fields.append(self.alloc, .{
                        .loc = ft.loc,
                        .attrs = fattrs.items,
                        .ty = ty,
                        .name = ft.text,
                        .nameLoc = ft.loc,
                        .arrayDims = dims,
                    });
                    if (self.eat(.comma)) continue;
                    break;
                }
                _ = try self.expect(.semi, "';'");
            }
            _ = try self.expect(.rbrace, "'}'");
            _ = try self.expect(.semi, "';'");
            try decls.append(self.alloc, .{ .struct_ = .{
                .loc = startTok.loc,
                .attrs = prefix.attrs,
                .name = nameTok.text,
                .nameLoc = nameTok.loc,
                .fields = fields.items,
            } });
            return;
        }

        const ty = try self.parseTypeRef(prefix.quals);
        const nameTok = try self.expectIdent("declaration name");
        const directInit = self.looksLikeDirectInit(ty);
        if (self.at(.lparen) and !directInit) {
            const params = try self.parseParamList();
            var body: ?*ast.Stmt = null;
            if (self.eat(.semi)) {
                body = null;
            } else if (self.at(.lbrace)) {
                body = try self.parseStmt();
            } else {
                return self.rep.fail(self.peek().loc, "expected function body or ';'", .{});
            }
            const stage = stageFromAttrs(prefix.attrs, prefix.stage);
            try decls.append(self.alloc, .{ .func = .{
                .loc = nameTok.loc,
                .attrs = prefix.attrs,
                .stage = stage,
                .quals = prefix.quals,
                .retTy = ty,
                .name = nameTok.text,
                .nameLoc = nameTok.loc,
                .params = params,
                .body = body,
            } });
            return;
        }
        if (directInit) {
            const initExpr = try self.parseDirectInit(nameTok.loc, ty.base);
            _ = try self.expect(.semi, "';'");
            const v = try self.alloc.create(ast.VarDecl);
            v.* = .{
                .loc = nameTok.loc,
                .attrs = prefix.attrs,
                .quals = prefix.quals,
                .ty = ty,
                .name = nameTok.text,
                .nameLoc = nameTok.loc,
                .arrayDims = &.{},
                .init = initExpr,
            };
            try decls.append(self.alloc, .{ .global = v.* });
            return;
        }
        // global variable declaration (possibly several declarators)
        var first = true;
        while (true) {
            const declTy = ty;
            var declName = nameTok.text;
            var declLoc = nameTok.loc;
            if (!first) {
                const nt = try self.expectIdent("variable name");
                declName = nt.text;
                declLoc = nt.loc;
            }
            const dims = try self.parseArrayDims();
            var initExpr: ?*ast.Expr = null;
            if (self.eat(.assign)) initExpr = try self.parseInitializer();
            const v = try self.alloc.create(ast.VarDecl);
            v.* = .{
                .loc = declLoc,
                .attrs = prefix.attrs,
                .quals = prefix.quals,
                .ty = declTy,
                .name = declName,
                .nameLoc = declLoc,
                .arrayDims = dims,
                .init = initExpr,
            };
            try decls.append(self.alloc, .{ .global = v.* });
            first = false;
            if (self.eat(.comma)) continue;
            break;
        }
        _ = try self.expect(.semi, "';'");
    }

    fn parseUnit(self: *Parser) !ast.Unit {
        try self.prescanTypes();
        var decls: std.ArrayList(ast.TopDecl) = .empty;
        while (!self.at(.eof)) {
            const before = self.pos;
            try self.parseTopLevel(&decls);
            if (self.pos == before and !self.at(.eof)) {
                return self.rep.fail(self.peek().loc, "unexpected token '{s}'", .{self.peek().text});
            }
        }
        return .{ .decls = decls.items };
    }
};

fn isFloatLiteral(text: []const u8) bool {
    if (text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) return false;
    if (std.mem.indexOfScalar(u8, text, '.') != null) return true;
    if (std.mem.indexOfAny(u8, text, "eE") != null) return true;
    const last = text[text.len - 1];
    return last == 'f' or last == 'F' or last == 'h' or last == 'H';
}

// Parses a token stream into a translation unit.
pub fn parse(alloc: std.mem.Allocator, toks: []Token, rep: *diag.Reporter) !ast.Unit {
    var p = Parser.init(alloc, toks, rep);
    return p.parseUnit();
}
