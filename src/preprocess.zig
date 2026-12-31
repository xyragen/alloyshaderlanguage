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

// Loads a quoted include file. The returned text must stay alive for the
// duration of compilation. Returning null reports a missing include.
pub const IncludeLoader = struct {
    ctx: *anyopaque,
    loadFn: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, including_file: []const u8, path: []const u8) ?[]const u8,
};

pub const Result = struct {
    text: []const u8,
    map: diag.SourceMap,
};

const Macro = struct {
    params: ?[]const []const u8,
    body: []const u8,
};

const Cond = struct {
    parent_active: bool,
    taken: bool,
    active: bool,
    seen_else: bool,
};

const CleanResult = union(enum) {
    ok: []u8,
    unterminated_comment: diag.Loc,
};

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn trimSpace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

fn trimLeft(s: []const u8) []const u8 {
    return std.mem.trimStart(u8, s, " \t\r");
}

// Removes comments and normalizes line endings while preserving line count.
fn stripComments(alloc: std.mem.Allocator, src: []const u8) !CleanResult {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const State = enum { normal, line_comment, block_comment, string, char };
    var state: State = .normal;
    var i: usize = 0;
    var line: u32 = 1;
    var col: u32 = 1;
    var commentStart = diag.Loc{};

    while (i < src.len) {
        const c = src[i];
        switch (state) {
            .normal => {
                if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
                    state = .line_comment;
                    i += 2;
                    col += 2;
                    continue;
                }
                if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
                    commentStart = .{ .line = line, .col = col };
                    state = .block_comment;
                    i += 2;
                    col += 2;
                    continue;
                }
                if (c == '"') {
                    state = .string;
                    try out.append(alloc, c);
                    i += 1;
                    col += 1;
                    continue;
                }
                if (c == '\'') {
                    state = .char;
                    try out.append(alloc, c);
                    i += 1;
                    col += 1;
                    continue;
                }
                if (c == '\r') {
                    i += 1;
                    continue;
                }
                try out.append(alloc, c);
                if (c == '\n') {
                    line += 1;
                    col = 1;
                } else col += 1;
                i += 1;
            },
            .line_comment => {
                if (c == '\n') {
                    try out.append(alloc, '\n');
                    line += 1;
                    col = 1;
                    state = .normal;
                }
                i += 1;
            },
            .block_comment => {
                if (c == '*' and i + 1 < src.len and src[i + 1] == '/') {
                    try out.append(alloc, ' ');
                    state = .normal;
                    i += 2;
                    col += 2;
                    continue;
                }
                if (c == '\n') {
                    try out.append(alloc, '\n');
                    line += 1;
                    col = 1;
                } else col += 1;
                i += 1;
                if (i == src.len) {
                    out.deinit(alloc);
                    return .{ .unterminated_comment = commentStart };
                }
            },
            .string, .char => {
                const endQuote: u8 = if (state == .string) '"' else '\'';
                if (c == '\\' and i + 1 < src.len) {
                    try out.append(alloc, c);
                    try out.append(alloc, src[i + 1]);
                    i += 2;
                    col += 2;
                    continue;
                }
                try out.append(alloc, c);
                if (c == '\n') {
                    line += 1;
                    col = 1;
                    state = .normal;
                } else {
                    col += 1;
                    if (c == endQuote) state = .normal;
                }
                i += 1;
            },
        }
    }
    return .{ .ok = try out.toOwnedSlice(alloc) };
}

const Prep = struct {
    alloc: std.mem.Allocator,
    rep: *diag.Reporter,
    out: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(diag.LineMapEntry) = .empty,
    files: std.ArrayList(diag.SourceFile) = .empty,
    macros: std.StringHashMap(Macro),
    conds: std.ArrayList(Cond) = .empty,
    disabled: std.ArrayList([]const u8) = .empty,
    loader: ?IncludeLoader,
    depth: u32 = 0,
    onceFiles: std.AutoHashMap(u32, void),
    doneOnce: std.AutoHashMap(u32, void),
    map: diag.SourceMap = .{},

    fn init(alloc: std.mem.Allocator, rep: *diag.Reporter, loader: ?IncludeLoader) Prep {
        return .{
            .alloc = alloc,
            .rep = rep,
            .macros = std.StringHashMap(Macro).init(alloc),
            .loader = loader,
            .onceFiles = std.AutoHashMap(u32, void).init(alloc),
            .doneOnce = std.AutoHashMap(u32, void).init(alloc),
        };
    }

    fn sync(self: *Prep) void {
        self.map.text = self.out.items;
        self.map.files = self.files.items;
        self.map.lines = self.lines.items;
    }

    fn emitLine(self: *Prep, file: u32, line: u32, content: []const u8) !void {
        try self.out.appendSlice(self.alloc, content);
        try self.out.append(self.alloc, '\n');
        try self.lines.append(self.alloc, .{ .file = file, .line = line });
        self.sync();
    }

    fn failLine(self: *Prep, file: u32, line: u32, col: u32, comptime fmt: []const u8, args: anytype) diag.CompileError {
        self.out.append(self.alloc, '\n') catch {};
        self.lines.append(self.alloc, .{ .file = file, .line = line }) catch {};
        self.sync();
        const loc = diag.Loc{ .line = @intCast(self.lines.items.len), .col = (if (col > 0) col else 1) };
        return self.rep.fail(loc, fmt, args);
    }

    fn active(self: *const Prep) bool {
        if (self.conds.items.len == 0) return true;
        return self.conds.items[self.conds.items.len - 1].active;
    }

    fn processFile(self: *Prep, fileIdx: u32, src: []const u8) (std.mem.Allocator.Error || diag.CompileError)!void {
        if (self.depth > 64) {
            return self.failLine(fileIdx, 1, 1, "include nesting is too deep", .{});
        }

        const cleaned = switch (try stripComments(self.alloc, src)) {
            .ok => |t| t,
            .unterminated_comment => |loc| {
                // Add mappings up to the error line so the reporter resolves it.
                var k: u32 = 1;
                while (k <= loc.line) : (k += 1) {
                    self.out.append(self.alloc, '\n') catch {};
                    self.lines.append(self.alloc, .{ .file = fileIdx, .line = k }) catch {};
                }
                self.sync();
                return self.rep.fail(.{ .line = @intCast(self.lines.items.len), .col = loc.col }, "unterminated block comment", .{});
            },
        };

        const startConds = self.conds.items.len;
        var pos: usize = 0;
        var lineNo: u32 = 1;
        while (pos < cleaned.len) : (lineNo += 1) {
            const nl = std.mem.indexOfScalarPos(u8, cleaned, pos, '\n');
            const end = nl orelse cleaned.len;
            const rawLine = cleaned[pos..end];
            pos = if (nl) |n| n + 1 else cleaned.len;

            const line = trimLeft(rawLine);
            if (line.len > 0 and line[0] == '#') {
                try self.directive(fileIdx, lineNo, line, &self.conds);
                continue;
            }

            if (!self.active()) {
                try self.emitLine(fileIdx, lineNo, "");
                continue;
            }

            var expanded: std.ArrayList(u8) = .empty;
            defer expanded.deinit(self.alloc);
            self.expandText(line, &expanded, 0) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.failLine(fileIdx, lineNo, 1, "macro expansion failed", .{}),
            };
            try self.emitLine(fileIdx, lineNo, expanded.items);
        }

        if (self.conds.items.len != startConds) {
            self.conds.items.len = startConds;
            return self.failLine(fileIdx, lineNo, 1, "unterminated #if block", .{});
        }
    }

    fn directive(self: *Prep, fileIdx: u32, lineNo: u32, line: []const u8, conds: *std.ArrayList(Cond)) (std.mem.Allocator.Error || diag.CompileError)!void {
        var i: usize = 1;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
        const nameStart = i;
        while (i < line.len and isIdentChar(line[i])) : (i += 1) {}
        const dname = line[nameStart..i];
        const rest = trimSpace(line[i..]);

        if (std.mem.eql(u8, dname, "if") or std.mem.eql(u8, dname, "ifdef") or std.mem.eql(u8, dname, "ifndef")) {
            const parent = self.active();
            var val = false;
            if (parent) {
                if (std.mem.eql(u8, dname, "if")) {
                    val = self.evalIf(rest) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        return self.failLine(fileIdx, lineNo, 1, "invalid #if expression", .{});
                    };
                } else {
                    var j: usize = 0;
                    while (j < rest.len and isIdentChar(rest[j])) : (j += 1) {}
                    if (j == 0) return self.failLine(fileIdx, lineNo, 1, "expected macro name after #{s}", .{dname});
                    const mname = rest[0..j];
                    const defined = self.macros.contains(mname);
                    val = if (std.mem.eql(u8, dname, "ifdef")) defined else !defined;
                }
            }
            try conds.append(self.alloc, .{ .parent_active = parent, .taken = val, .active = val, .seen_else = false });
            try self.emitLine(fileIdx, lineNo, "");
            return;
        }
        if (std.mem.eql(u8, dname, "elif")) {
            if (conds.items.len == 0) return self.failLine(fileIdx, lineNo, 1, "#elif without #if", .{});
            const top = &conds.items[conds.items.len - 1];
            if (top.seen_else) return self.failLine(fileIdx, lineNo, 1, "#elif after #else", .{});
            if (!top.parent_active or top.taken) {
                top.active = false;
            } else {
                const val = self.evalIf(rest) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return self.failLine(fileIdx, lineNo, 1, "invalid #elif expression", .{});
                };
                top.active = val;
                top.taken = val;
            }
            try self.emitLine(fileIdx, lineNo, "");
            return;
        }
        if (std.mem.eql(u8, dname, "else")) {
            if (conds.items.len == 0) return self.failLine(fileIdx, lineNo, 1, "#else without #if", .{});
            const top = &conds.items[conds.items.len - 1];
            if (top.seen_else) return self.failLine(fileIdx, lineNo, 1, "duplicate #else", .{});
            top.seen_else = true;
            top.active = top.parent_active and !top.taken;
            top.taken = true;
            try self.emitLine(fileIdx, lineNo, "");
            return;
        }
        if (std.mem.eql(u8, dname, "endif")) {
            if (conds.items.len == 0) return self.failLine(fileIdx, lineNo, 1, "#endif without #if", .{});
            _ = conds.pop();
            try self.emitLine(fileIdx, lineNo, "");
            return;
        }

        if (!self.active()) {
            try self.emitLine(fileIdx, lineNo, "");
            return;
        }

        if (std.mem.eql(u8, dname, "define")) {
            var j: usize = 0;
            while (j < rest.len and isIdentChar(rest[j])) : (j += 1) {}
            if (j == 0) return self.failLine(fileIdx, lineNo, 1, "expected macro name after #define", .{});
            const mname = rest[0..j];
            var params: ?[]const []const u8 = null;
            if (j < rest.len and rest[j] == '(') {
                var paramsList: std.ArrayList([]const u8) = .empty;
                const close = std.mem.indexOfScalarPos(u8, rest, j, ')') orelse
                    return self.failLine(fileIdx, lineNo, 1, "unterminated macro parameter list", .{});
                const inner = rest[j + 1 .. close];
                if (trimSpace(inner).len > 0) {
                    var it = std.mem.splitScalar(u8, inner, ',');
                    while (it.next()) |p| {
                        const pname = trimSpace(p);
                        try paramsList.append(self.alloc, pname);
                    }
                }
                params = try paramsList.toOwnedSlice(self.alloc);
                j = close + 1;
            }
            const body = trimSpace(rest[j..]);
            try self.macros.put(mname, .{ .params = params, .body = body });
            try self.emitLine(fileIdx, lineNo, "");
            return;
        }
        if (std.mem.eql(u8, dname, "undef")) {
            var j: usize = 0;
            while (j < rest.len and isIdentChar(rest[j])) : (j += 1) {}
            if (j > 0) _ = self.macros.remove(rest[0..j]);
            try self.emitLine(fileIdx, lineNo, "");
            return;
        }
        if (std.mem.eql(u8, dname, "include")) {
            if (rest.len == 0) return self.failLine(fileIdx, lineNo, 1, "expected file name after #include", .{});
            if (rest[0] == '<') {
                if (std.mem.indexOfScalar(u8, rest, '>') == null) {
                    return self.failLine(fileIdx, lineNo, 1, "unterminated system include", .{});
                }
                try self.emitLine(fileIdx, lineNo, trimSpace(line));
                return;
            }
            if (rest[0] == '"') {
                const close = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse
                    return self.failLine(fileIdx, lineNo, 1, "unterminated include path", .{});
                const incPath = rest[1..close];
                const loader = self.loader orelse
                    return self.failLine(fileIdx, lineNo, 1, "cannot open include file \"{s}\"", .{incPath});
                const curName = if (fileIdx < self.files.items.len) self.files.items[fileIdx].name else "";
                const dir = std.fs.path.dirname(curName) orelse "";
                const resolved = if (dir.len > 0)
                    try std.fs.path.join(self.alloc, &.{ dir, incPath })
                else
                    try self.alloc.dupe(u8, incPath);
                const src = loader.loadFn(loader.ctx, self.alloc, curName, resolved) orelse
                    return self.failLine(fileIdx, lineNo, 1, "cannot open include file \"{s}\"", .{incPath});

                var incIdx: ?u32 = null;
                for (self.files.items, 0..) |f, idx| {
                    if (std.mem.eql(u8, f.name, resolved)) {
                        incIdx = @intCast(idx);
                        break;
                    }
                }
                if (incIdx == null) {
                    incIdx = @intCast(self.files.items.len);
                    try self.files.append(self.alloc, .{ .name = resolved, .text = src });
                }
                try self.emitLine(fileIdx, lineNo, "");
                if (self.doneOnce.contains(incIdx.?)) return;
                self.depth += 1;
                try self.processFile(incIdx.?, src);
                self.depth -= 1;
                if (self.onceFiles.contains(incIdx.?)) try self.doneOnce.put(incIdx.?, {});
                return;
            }
            return self.failLine(fileIdx, lineNo, 1, "expected file name after #include", .{});
        }
        if (std.mem.eql(u8, dname, "pragma")) {
            if (std.mem.eql(u8, rest, "once")) {
                try self.onceFiles.put(fileIdx, {});
                try self.emitLine(fileIdx, lineNo, "");
                return;
            }
            try self.emitLine(fileIdx, lineNo, trimSpace(line));
            return;
        }
        if (std.mem.eql(u8, dname, "error")) {
            return self.failLine(fileIdx, lineNo, 1, "#error {s}", .{rest});
        }
        if (std.mem.eql(u8, dname, "warning") or std.mem.eql(u8, dname, "line")) {
            try self.emitLine(fileIdx, lineNo, "");
            return;
        }
        return self.failLine(fileIdx, lineNo, 1, "unknown preprocessor directive #{s}", .{dname});
    }

    fn isDisabled(self: *const Prep, name: []const u8) bool {
        for (self.disabled.items) |d| {
            if (std.mem.eql(u8, d, name)) return true;
        }
        return false;
    }

    fn expandText(self: *Prep, text: []const u8, out: *std.ArrayList(u8), depth: u32) !void {
        if (depth > 64) {
            try out.appendSlice(self.alloc, text);
            return;
        }
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c == '"' or c == '\'') {
                const start = i;
                const quote = c;
                i += 1;
                while (i < text.len) {
                    if (text[i] == '\\' and i + 1 < text.len) {
                        i += 2;
                        continue;
                    }
                    if (text[i] == quote) {
                        i += 1;
                        break;
                    }
                    i += 1;
                }
                try out.appendSlice(self.alloc, text[start..i]);
                continue;
            }
            if (isIdentStart(c)) {
                const start = i;
                i += 1;
                while (i < text.len and isIdentChar(text[i])) : (i += 1) {}
                const word = text[start..i];
                if (self.macros.get(word)) |m| {
                    if (!self.isDisabled(word)) {
                        if (m.params) |params| {
                            var k = i;
                            while (k < text.len and (text[k] == ' ' or text[k] == '\t')) : (k += 1) {}
                            if (k < text.len and text[k] == '(') {
                                const call = try self.parseMacroCall(text, k, params.len);
                                if (call.args.len != params.len) {
                                    return error.MacroArgCount;
                                }
                                var expandedArgs: std.ArrayList([]const u8) = .empty;
                                for (call.args) |arg| {
                                    var abuf: std.ArrayList(u8) = .empty;
                                    try self.expandText(arg, &abuf, depth + 1);
                                    try expandedArgs.append(self.alloc, abuf.items);
                                }
                                const subst = try self.substitute(m, params, call.args, expandedArgs.items);
                                try self.disabled.append(self.alloc, word);
                                try self.expandText(subst, out, depth + 1);
                                _ = self.disabled.pop();
                                i = call.end;
                                continue;
                            }
                        } else {
                            try self.disabled.append(self.alloc, word);
                            try self.expandText(m.body, out, depth + 1);
                            _ = self.disabled.pop();
                            continue;
                        }
                    }
                }
                try out.appendSlice(self.alloc, word);
                continue;
            }
            if (isDigit(c) or (c == '.' and i + 1 < text.len and isDigit(text[i + 1]))) {
                const start = i;
                i += 1;
                while (i < text.len) {
                    const n = text[i];
                    if (isIdentChar(n) or n == '.') {
                        i += 1;
                    } else if ((n == '+' or n == '-') and i > start and
                        (text[i - 1] == 'e' or text[i - 1] == 'E' or text[i - 1] == 'p' or text[i - 1] == 'P'))
                    {
                        i += 1;
                    } else break;
                }
                try out.appendSlice(self.alloc, text[start..i]);
                continue;
            }
            try out.append(self.alloc, c);
            i += 1;
        }
    }

    const MacroCall = struct {
        args: []const []const u8,
        end: usize,
    };

    fn parseMacroCall(self: *Prep, text: []const u8, open: usize, paramCount: usize) !MacroCall {
        var args: std.ArrayList([]const u8) = .empty;
        var depth: u32 = 0;
        var argStart = open + 1;
        var i = open + 1;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (c == '"' or c == '\'') {
                const quote = c;
                i += 1;
                while (i < text.len) : (i += 1) {
                    if (text[i] == '\\' and i + 1 < text.len) {
                        i += 1;
                        continue;
                    }
                    if (text[i] == quote) break;
                }
                continue;
            }
            if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                if (depth == 0) {
                    const rawArgs = trimSpace(text[argStart..i]);
                    if (rawArgs.len == 0) {
                        if (paramCount > 0) try args.append(self.alloc, rawArgs);
                    } else {
                        try args.append(self.alloc, rawArgs);
                    }
                    return .{ .args = args.items, .end = i + 1 };
                }
                depth -= 1;
            } else if (c == ',' and depth == 0) {
                try args.append(self.alloc, trimSpace(text[argStart..i]));
                argStart = i + 1;
            }
        }
        return error.UnterminatedMacroCall;
    }

    fn paramIndex(params: []const []const u8, name: []const u8) ?usize {
        for (params, 0..) |p, idx| {
            if (std.mem.eql(u8, p, name)) return idx;
        }
        return null;
    }

    fn substitute(self: *Prep, m: Macro, params: []const []const u8, rawArgs: []const []const u8, args: []const []const u8) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        const body = m.body;
        var i: usize = 0;
        while (i < body.len) {
            const c = body[i];
            if (c == '"' or c == '\'') {
                const start = i;
                const quote = c;
                i += 1;
                while (i < body.len) {
                    if (body[i] == '\\' and i + 1 < body.len) {
                        i += 2;
                        continue;
                    }
                    if (body[i] == quote) {
                        i += 1;
                        break;
                    }
                    i += 1;
                }
                try buf.appendSlice(self.alloc, body[start..i]);
                continue;
            }
            if (c == '#' and i + 1 < body.len and body[i + 1] == '#') {
                try buf.appendSlice(self.alloc, "##");
                i += 2;
                continue;
            }
            if (c == '#') {
                var k = i + 1;
                while (k < body.len and (body[k] == ' ' or body[k] == '\t')) : (k += 1) {}
                const idStart = k;
                while (k < body.len and isIdentChar(body[k])) : (k += 1) {}
                if (k > idStart) {
                    if (paramIndex(params, body[idStart..k])) |pi| {
                        // stringize the raw argument
                        try buf.append(self.alloc, '"');
                        const raw = trimSpace(rawArgs[pi]);
                        for (raw) |rc| {
                            if (rc == '"' or rc == '\\') try buf.append(self.alloc, '\\');
                            try buf.append(self.alloc, rc);
                        }
                        try buf.append(self.alloc, '"');
                        i = k;
                        continue;
                    }
                }
                try buf.append(self.alloc, '#');
                i += 1;
                continue;
            }
            if (isIdentStart(c)) {
                const start = i;
                i += 1;
                while (i < body.len and isIdentChar(body[i])) : (i += 1) {}
                const word = body[start..i];
                if (paramIndex(params, word)) |pi| {
                    try buf.appendSlice(self.alloc, args[pi]);
                } else {
                    try buf.appendSlice(self.alloc, word);
                }
                continue;
            }
            try buf.append(self.alloc, c);
            i += 1;
        }
        return self.applyPaste(buf.items);
    }

    // Joins tokens separated by ## in a substituted macro body.
    fn applyPaste(self: *Prep, text: []const u8) ![]const u8 {
        if (std.mem.indexOf(u8, text, "##") == null) return text;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c == '"' or c == '\'') {
                const start = i;
                const quote = c;
                i += 1;
                while (i < text.len) {
                    if (text[i] == '\\' and i + 1 < text.len) {
                        i += 2;
                        continue;
                    }
                    if (text[i] == quote) {
                        i += 1;
                        break;
                    }
                    i += 1;
                }
                try out.appendSlice(self.alloc, text[start..i]);
                continue;
            }
            if (c == '#' and i + 1 < text.len and text[i + 1] == '#') {
                while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) {
                    _ = out.pop();
                }
                i += 2;
                while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
                continue;
            }
            try out.append(self.alloc, c);
            i += 1;
        }
        return out.items;
    }

    fn evalIf(self: *Prep, expr: []const u8) !bool {
        // Resolve defined() before macro expansion.
        var defOut: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < expr.len) {
            if (isIdentStart(expr[i])) {
                const start = i;
                i += 1;
                while (i < expr.len and isIdentChar(expr[i])) : (i += 1) {}
                const word = expr[start..i];
                if (std.mem.eql(u8, word, "defined")) {
                    var k = i;
                    while (k < expr.len and (expr[k] == ' ' or expr[k] == '\t')) : (k += 1) {}
                    var hasParen = false;
                    if (k < expr.len and expr[k] == '(') {
                        hasParen = true;
                        k += 1;
                        while (k < expr.len and (expr[k] == ' ' or expr[k] == '\t')) : (k += 1) {}
                    }
                    const idStart = k;
                    while (k < expr.len and isIdentChar(expr[k])) : (k += 1) {}
                    const id = expr[idStart..k];
                    if (hasParen) {
                        while (k < expr.len and (expr[k] == ' ' or expr[k] == '\t')) : (k += 1) {}
                        if (k < expr.len and expr[k] == ')') k += 1;
                    }
                    if (id.len == 0) return error.BadIfExpression;
                    try defOut.appendSlice(self.alloc, if (self.macros.contains(id)) "1" else "0");
                    i = k;
                    continue;
                }
                try defOut.appendSlice(self.alloc, word);
                continue;
            }
            try defOut.append(self.alloc, expr[i]);
            i += 1;
        }

        var expanded: std.ArrayList(u8) = .empty;
        self.expandText(defOut.items, &expanded, 0) catch return error.BadIfExpression;

        var ev = IfEval{ .alloc = self.alloc, .text = expanded.items };
        ev.tokenize() catch return error.BadIfExpression;
        const v = ev.parseExpr() catch return error.BadIfExpression;
        if (ev.pos != ev.toks.items.len) return error.BadIfExpression;
        return v != 0;
    }
};

const IfToken = struct {
    kind: enum { num, ident, op },
    text: []const u8,
    value: i64,
};

const IfEval = struct {
    alloc: std.mem.Allocator,
    text: []const u8,
    toks: std.ArrayList(IfToken) = .empty,
    pos: usize = 0,

    fn tokenize(self: *IfEval) !void {
        var i: usize = 0;
        const t = self.text;
        while (i < t.len) {
            const c = t[i];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                i += 1;
                continue;
            }
            if (isDigit(c)) {
                const start = i;
                i += 1;
                while (i < t.len and (isIdentChar(t[i]) or t[i] == '\'')) : (i += 1) {}
                const raw = t[start..i];
                var base: u8 = 10;
                var digits = raw;
                if (digits.len > 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
                    base = 16;
                    digits = digits[2..];
                } else if (digits.len > 2 and digits[0] == '0' and (digits[1] == 'b' or digits[1] == 'B')) {
                    base = 2;
                    digits = digits[2..];
                }
                var end = digits.len;
                while (end > 0 and (digits[end - 1] == 'u' or digits[end - 1] == 'U' or digits[end - 1] == 'l' or digits[end - 1] == 'L')) end -= 1;
                const val = std.fmt.parseInt(i64, digits[0..end], base) catch 0;
                try self.toks.append(self.alloc, .{ .kind = .num, .text = raw, .value = val });
                continue;
            }
            if (isIdentStart(c)) {
                const start = i;
                i += 1;
                while (i < t.len and isIdentChar(t[i])) : (i += 1) {}
                try self.toks.append(self.alloc, .{ .kind = .ident, .text = t[start..i], .value = 0 });
                continue;
            }
            const two: []const u8 = if (i + 1 < t.len) t[i .. i + 2] else "";
            const twoOps = [_][]const u8{ "||", "&&", "==", "!=", "<=", ">=", "<<", ">>" };
            var matched = false;
            for (twoOps) |op| {
                if (two.len == 2 and std.mem.eql(u8, two, op)) {
                    try self.toks.append(self.alloc, .{ .kind = .op, .text = two, .value = 0 });
                    i += 2;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
            try self.toks.append(self.alloc, .{ .kind = .op, .text = t[i .. i + 1], .value = 0 });
            i += 1;
        }
    }

    fn peekOp(self: *IfEval, op: []const u8) bool {
        if (self.pos >= self.toks.items.len) return false;
        const t = self.toks.items[self.pos];
        return t.kind == .op and std.mem.eql(u8, t.text, op);
    }

    fn eatOp(self: *IfEval, op: []const u8) bool {
        if (self.peekOp(op)) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn parseExpr(self: *IfEval) anyerror!i64 {
        return self.parseBinary(0);
    }

    const OpInfo = struct { text: []const u8, prec: u8 };

    fn parseBinary(self: *IfEval, minPrec: u8) anyerror!i64 {
        var lhs = try self.parseUnary();
        const table = [_]OpInfo{
            .{ .text = "||", .prec = 1 },
            .{ .text = "&&", .prec = 2 },
            .{ .text = "|", .prec = 3 },
            .{ .text = "^", .prec = 4 },
            .{ .text = "&", .prec = 5 },
            .{ .text = "==", .prec = 6 },
            .{ .text = "!=", .prec = 6 },
            .{ .text = "<", .prec = 7 },
            .{ .text = ">", .prec = 7 },
            .{ .text = "<=", .prec = 7 },
            .{ .text = ">=", .prec = 7 },
            .{ .text = "<<", .prec = 8 },
            .{ .text = ">>", .prec = 8 },
            .{ .text = "+", .prec = 9 },
            .{ .text = "-", .prec = 9 },
            .{ .text = "*", .prec = 10 },
            .{ .text = "/", .prec = 10 },
            .{ .text = "%", .prec = 10 },
        };
        while (self.pos < self.toks.items.len) {
            const tok = self.toks.items[self.pos];
            if (tok.kind != .op) break;
            var prec: u8 = 0;
            for (table) |info| {
                if (std.mem.eql(u8, tok.text, info.text)) {
                    prec = info.prec;
                    break;
                }
            }
            if (prec == 0 or prec < minPrec) break;
            const op = tok.text;
            self.pos += 1;
            const rhs = try self.parseBinary(prec + 1);
            if (std.mem.eql(u8, op, "||")) {
                lhs = if (lhs != 0 or rhs != 0) 1 else 0;
            } else if (std.mem.eql(u8, op, "&&")) {
                lhs = if (lhs != 0 and rhs != 0) 1 else 0;
            } else if (std.mem.eql(u8, op, "|")) {
                lhs = lhs | rhs;
            } else if (std.mem.eql(u8, op, "^")) {
                lhs = lhs ^ rhs;
            } else if (std.mem.eql(u8, op, "&")) {
                lhs = lhs & rhs;
            } else if (std.mem.eql(u8, op, "==")) {
                lhs = if (lhs == rhs) 1 else 0;
            } else if (std.mem.eql(u8, op, "!=")) {
                lhs = if (lhs != rhs) 1 else 0;
            } else if (std.mem.eql(u8, op, "<")) {
                lhs = if (lhs < rhs) 1 else 0;
            } else if (std.mem.eql(u8, op, ">")) {
                lhs = if (lhs > rhs) 1 else 0;
            } else if (std.mem.eql(u8, op, "<=")) {
                lhs = if (lhs <= rhs) 1 else 0;
            } else if (std.mem.eql(u8, op, ">=")) {
                lhs = if (lhs >= rhs) 1 else 0;
            } else if (std.mem.eql(u8, op, "<<")) {
                lhs = lhs << @intCast(@as(u64, @bitCast(rhs)) & 63);
            } else if (std.mem.eql(u8, op, ">>")) {
                lhs = lhs >> @intCast(@as(u64, @bitCast(rhs)) & 63);
            } else if (std.mem.eql(u8, op, "+")) {
                lhs = lhs +% rhs;
            } else if (std.mem.eql(u8, op, "-")) {
                lhs = lhs -% rhs;
            } else if (std.mem.eql(u8, op, "*")) {
                lhs = lhs *% rhs;
            } else if (std.mem.eql(u8, op, "/")) {
                lhs = if (rhs == 0) 0 else @divTrunc(lhs, rhs);
            } else if (std.mem.eql(u8, op, "%")) {
                lhs = if (rhs == 0) 0 else @rem(lhs, rhs);
            }
        }
        return lhs;
    }

    fn parseUnary(self: *IfEval) anyerror!i64 {
        if (self.pos < self.toks.items.len) {
            const tok = self.toks.items[self.pos];
            if (tok.kind == .op) {
                if (std.mem.eql(u8, tok.text, "!")) {
                    self.pos += 1;
                    return if ((try self.parseUnary()) == 0) 1 else 0;
                }
                if (std.mem.eql(u8, tok.text, "~")) {
                    self.pos += 1;
                    return ~(try self.parseUnary());
                }
                if (std.mem.eql(u8, tok.text, "-")) {
                    self.pos += 1;
                    return -(try self.parseUnary());
                }
                if (std.mem.eql(u8, tok.text, "+")) {
                    self.pos += 1;
                    return try self.parseUnary();
                }
            }
        }
        return self.parsePrimary();
    }

    fn parsePrimary(self: *IfEval) anyerror!i64 {
        if (self.pos >= self.toks.items.len) return error.BadIfExpression;
        const tok = self.toks.items[self.pos];
        if (tok.kind == .num) {
            self.pos += 1;
            return tok.value;
        }
        if (tok.kind == .ident) {
            self.pos += 1;
            if (std.mem.eql(u8, tok.text, "true")) return 1;
            if (std.mem.eql(u8, tok.text, "false")) return 0;
            return 0;
        }
        if (tok.kind == .op and std.mem.eql(u8, tok.text, "(")) {
            self.pos += 1;
            const v = try self.parseExpr();
            if (!self.eatOp(")")) return error.BadIfExpression;
            return v;
        }
        return error.BadIfExpression;
    }
};

// Preprocesses a translation unit and returns the output text with a source
// map that ties every output line back to its original file and line.
pub fn preprocess(
    alloc: std.mem.Allocator,
    mainName: []const u8,
    mainSrc: []const u8,
    loader: ?IncludeLoader,
    rep: *diag.Reporter,
) !Result {
    var prep = Prep.init(alloc, rep, loader);
    try prep.files.append(alloc, .{ .name = mainName, .text = mainSrc });
    prep.sync();
    rep.sm = &prep.map;
    try prep.processFile(0, mainSrc);
    prep.sync();
    return .{ .text = try prep.out.toOwnedSlice(alloc), .map = prep.map };
}
