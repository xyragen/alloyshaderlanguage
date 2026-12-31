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

pub const Loc = struct {
    line: u32 = 1,
    col: u32 = 1,
};

pub const SourceFile = struct {
    name: []const u8,
    text: []const u8,
};

pub const LineMapEntry = struct {
    file: u32,
    line: u32,
};

// Ties preprocessed line numbers back to the original files.
pub const SourceMap = struct {
    text: []const u8 = "",
    files: []const SourceFile = &.{},
    lines: []const LineMapEntry = &.{},

    pub fn resolve(self: *const SourceMap, line: u32) LineMapEntry {
        if (line == 0 or line > self.lines.len) return .{ .file = 0, .line = line };
        return self.lines[line - 1];
    }

    pub fn sourceLine(self: *const SourceMap, line: u32) []const u8 {
        if (line == 0) return "";
        var cur: u32 = 1;
        var start: usize = 0;
        const text = self.text;
        var i: usize = 0;
        while (i <= text.len) : (i += 1) {
            if (i == text.len or text[i] == '\n') {
                if (cur == line) return text[start..i];
                cur += 1;
                start = i + 1;
            }
        }
        return "";
    }
};

pub const CompileError = error{CompileError};

pub const Reporter = struct {
    sm: *const SourceMap,
    errors: u32 = 0,
    quiet: bool = false,

    pub fn fail(self: *Reporter, loc: Loc, comptime fmt: []const u8, args: anytype) CompileError {
        self.print(loc, fmt, args);
        self.errors += 1;
        return error.CompileError;
    }

    pub fn print(self: *const Reporter, loc: Loc, comptime fmt: []const u8, args: anytype) void {
        if (self.quiet) return;
        const mapped = self.sm.resolve(loc.line);
        const fname = if (mapped.file < self.sm.files.len) self.sm.files[mapped.file].name else "<unknown>";
        var msg: [1024]u8 = undefined;
        const text = std.fmt.bufPrint(&msg, fmt, args) catch "error message too long";
        std.debug.print("{s}:{d}:{d}: error: {s}\n", .{ fname, mapped.line, loc.col, text });
        const srcLine = self.sm.sourceLine(loc.line);
        if (srcLine.len > 0) {
            std.debug.print("  {s}\n", .{srcLine});
            var pad: u32 = 0;
            const col: u32 = if (loc.col > 0) loc.col else 1;
            while (pad + 1 < col and pad < 200) : (pad += 1) std.debug.print(" ", .{});
            std.debug.print("^\n", .{});
        }
    }
};
