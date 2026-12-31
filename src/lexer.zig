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

pub const Kind = enum {
    eof,
    ident,
    number,
    string,
    char,
    rawLine,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    semi,
    comma,
    dot,
    colon,
    colonColon,
    question,
    arrow,
    ellipsis,
    plus,
    minus,
    star,
    slash,
    percent,
    amp,
    pipe,
    caret,
    tilde,
    bang,
    assign,
    plusAssign,
    minusAssign,
    starAssign,
    slashAssign,
    percentAssign,
    ampAssign,
    pipeAssign,
    caretAssign,
    shlAssign,
    shrAssign,
    eq,
    ne,
    lt,
    gt,
    le,
    ge,
    andAnd,
    orOr,
    shl,
    shr,
    plusPlus,
    minusMinus,
};

pub const Token = struct {
    kind: Kind,
    text: []const u8,
    loc: diag.Loc,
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

// Splits preprocessed source into tokens. Directives kept for the output
// (system includes and pragmas) come back as rawLine tokens.
pub fn lex(alloc: std.mem.Allocator, src: []const u8, rep: *diag.Reporter) ![]Token {
    var out: std.ArrayList(Token) = .empty;
    defer out.deinit(alloc);

    var i: usize = 0;
    var line: u32 = 1;
    var col: u32 = 1;
    var atLineStart = true;

    while (i < src.len) {
        const c = src[i];

        if (c == '\n') {
            i += 1;
            line += 1;
            col = 1;
            atLineStart = true;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r') {
            i += 1;
            col += 1;
            continue;
        }

        const startLoc = diag.Loc{ .line = line, .col = col };
        const start = i;

        if (c == '#' and atLineStart) {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            var end = i;
            while (end > start and (src[end - 1] == ' ' or src[end - 1] == '\t' or src[end - 1] == '\r')) end -= 1;
            col += @intCast(i - start);
            try out.append(alloc, .{ .kind = .rawLine, .text = src[start..end], .loc = startLoc });
            atLineStart = false;
            continue;
        }
        atLineStart = false;

        // comments
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            col += 2;
            var closed = false;
            while (i < src.len) {
                if (src[i] == '*' and i + 1 < src.len and src[i + 1] == '/') {
                    i += 2;
                    col += 2;
                    closed = true;
                    break;
                }
                if (src[i] == '\n') {
                    line += 1;
                    col = 1;
                } else {
                    col += 1;
                }
                i += 1;
            }
            if (!closed) return rep.fail(startLoc, "unterminated block comment", .{});
            continue;
        }

        if (isIdentStart(c)) {
            i += 1;
            while (i < src.len and isIdentChar(src[i])) : (i += 1) {}
            col += @intCast(i - start);
            try out.append(alloc, .{ .kind = .ident, .text = src[start..i], .loc = startLoc });
            continue;
        }

        if (isDigit(c) or (c == '.' and i + 1 < src.len and isDigit(src[i + 1]))) {
            var sawDot = false;
            if (c == '.') sawDot = true;
            i += 1;
            while (i < src.len) {
                const n = src[i];
                if (isIdentChar(n)) {
                    i += 1;
                } else if (n == '.' and !sawDot) {
                    sawDot = true;
                    i += 1;
                } else if ((n == '+' or n == '-') and i > start and
                    (src[i - 1] == 'e' or src[i - 1] == 'E' or src[i - 1] == 'p' or src[i - 1] == 'P'))
                {
                    i += 1;
                } else break;
            }
            col += @intCast(i - start);
            try out.append(alloc, .{ .kind = .number, .text = src[start..i], .loc = startLoc });
            continue;
        }

        if (c == '"' or c == '\'') {
            const quote = c;
            i += 1;
            var closed = false;
            while (i < src.len) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    i += 2;
                    continue;
                }
                if (src[i] == '\n') break;
                if (src[i] == quote) {
                    i += 1;
                    closed = true;
                    break;
                }
                i += 1;
            }
            if (!closed) {
                return rep.fail(startLoc, "unterminated {s} literal", .{if (quote == '"') "string" else "character"});
            }
            col += @intCast(i - start);
            try out.append(alloc, .{
                .kind = if (quote == '"') .string else .char,
                .text = src[start..i],
                .loc = startLoc,
            });
            continue;
        }

        const rest = src[i..];
        const P = struct { text: []const u8, kind: Kind };
        const puncts = [_]P{
            .{ .text = "<<=", .kind = .shlAssign },
            .{ .text = ">>=", .kind = .shrAssign },
            .{ .text = "...", .kind = .ellipsis },
            .{ .text = "::", .kind = .colonColon },
            .{ .text = "->", .kind = .arrow },
            .{ .text = "++", .kind = .plusPlus },
            .{ .text = "--", .kind = .minusMinus },
            .{ .text = "<<", .kind = .shl },
            .{ .text = ">>", .kind = .shr },
            .{ .text = "<=", .kind = .le },
            .{ .text = ">=", .kind = .ge },
            .{ .text = "==", .kind = .eq },
            .{ .text = "!=", .kind = .ne },
            .{ .text = "&&", .kind = .andAnd },
            .{ .text = "||", .kind = .orOr },
            .{ .text = "+=", .kind = .plusAssign },
            .{ .text = "-=", .kind = .minusAssign },
            .{ .text = "*=", .kind = .starAssign },
            .{ .text = "/=", .kind = .slashAssign },
            .{ .text = "%=", .kind = .percentAssign },
            .{ .text = "&=", .kind = .ampAssign },
            .{ .text = "|=", .kind = .pipeAssign },
            .{ .text = "^=", .kind = .caretAssign },
            .{ .text = "(", .kind = .lparen },
            .{ .text = ")", .kind = .rparen },
            .{ .text = "{", .kind = .lbrace },
            .{ .text = "}", .kind = .rbrace },
            .{ .text = "[", .kind = .lbracket },
            .{ .text = "]", .kind = .rbracket },
            .{ .text = ";", .kind = .semi },
            .{ .text = ",", .kind = .comma },
            .{ .text = ".", .kind = .dot },
            .{ .text = ":", .kind = .colon },
            .{ .text = "?", .kind = .question },
            .{ .text = "+", .kind = .plus },
            .{ .text = "-", .kind = .minus },
            .{ .text = "*", .kind = .star },
            .{ .text = "/", .kind = .slash },
            .{ .text = "%", .kind = .percent },
            .{ .text = "&", .kind = .amp },
            .{ .text = "|", .kind = .pipe },
            .{ .text = "^", .kind = .caret },
            .{ .text = "~", .kind = .tilde },
            .{ .text = "!", .kind = .bang },
            .{ .text = "=", .kind = .assign },
            .{ .text = "<", .kind = .lt },
            .{ .text = ">", .kind = .gt },
        };
        var matched = false;
        for (puncts) |p| {
            if (rest.len >= p.text.len and std.mem.eql(u8, rest[0..p.text.len], p.text)) {
                i += p.text.len;
                col += @intCast(p.text.len);
                try out.append(alloc, .{ .kind = p.kind, .text = src[start..i], .loc = startLoc });
                matched = true;
                break;
            }
        }
        if (!matched) {
            return rep.fail(startLoc, "unexpected character '{c}'", .{c});
        }
    }

    try out.append(alloc, .{ .kind = .eof, .text = "", .loc = .{ .line = line, .col = col } });
    return out.toOwnedSlice(alloc);
}
