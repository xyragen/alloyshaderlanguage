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
const preprocess = @import("preprocess.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const sema = @import("sema.zig");
const codegen = @import("codegen.zig");

pub const IncludeLoader = preprocess.IncludeLoader;

// Compiles Alloy shader source to Metal Shading Language source text.
// All diagnostics are reported through rep. The returned buffer is owned by
// the caller's allocator. Errors:
//   error.CompileError when preprocessing, parsing or semantic checks fail.
//   Allocator.Error on out of memory.
pub fn compile(
    alloc: std.mem.Allocator,
    filename: []const u8,
    source: []const u8,
    loader: ?IncludeLoader,
    rep: *diag.Reporter,
) ![]u8 {
    const prep = preprocess.preprocess(alloc, filename, source, loader, rep) catch |err| return err;
    rep.sm = &prep.map;
    const toks = try lexer.lex(alloc, prep.text, rep);
    const unit = try parser.parse(alloc, toks, rep);
    _ = try sema.analyze(alloc, &unit, rep);
    return codegen.generate(alloc, &unit);
}
