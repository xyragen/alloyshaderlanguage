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

const version = "0.1.0";

const usageText =
    \\Usage: alloy [options] <file>
    \\
    \\Compiles Alloy shader source to Vulkan GLSL 450 (default) or MSL.
    \\
    \\Options:
    \\  -o, --output <file>   Write output to a file instead of stdout
    \\  -t, --target <name>   Output target: glsl (default) or msl
    \\  -e, --entry <name>    Entry point to emit when the file has several
    \\      --local-size <x[,y,z]>  Compute workgroup size (default 64,1,1)
    \\  -c, --check           Check for errors without writing output
    \\  -h, --help            Show this help text
    \\  -V, --version         Show the compiler version
    \\
;

const LoaderCtx = struct {
    io: std.Io,

    fn load(ctx: *anyopaque, alloc: std.mem.Allocator, including_file: []const u8, path: []const u8) ?[]const u8 {
        _ = including_file;
        const self: *LoaderCtx = @ptrCast(@alignCast(ctx));
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, alloc, .limited(16 * 1024 * 1024)) catch null;
    }
};

fn failExit(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt, args);
    std.process.exit(1);
}

fn parseLocalSize(text: []const u8) ?[3]u32 {
    var out = [3]u32{ 1, 1, 1 };
    var it = std.mem.splitScalar(u8, text, ',');
    var idx: usize = 0;
    while (it.next()) |part| {
        if (idx >= 3 or part.len == 0) return null;
        const v = std.fmt.parseInt(u32, part, 10) catch return null;
        if (v == 0 or v > 1024) return null;
        out[idx] = v;
        idx += 1;
    }
    if (idx == 0) return null;
    return out;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var checkOnly = false;
    var target: compiler.Target = .glsl;
    var entryPoint: ?[]const u8 = null;
    var localSize: ?[3]u32 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usageText});
            return;
        }
        if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            std.debug.print("alloy {s}\n", .{version});
            return;
        }
        if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--check")) {
            checkOnly = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= args.len) failExit("alloy: error: option '{s}' needs a file path\n", .{arg});
            output = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i >= args.len) failExit("alloy: error: option '{s}' needs a target name\n", .{arg});
            if (std.mem.eql(u8, args[i], "glsl")) {
                target = .glsl;
            } else if (std.mem.eql(u8, args[i], "msl")) {
                target = .msl;
            } else {
                failExit("alloy: error: unknown target '{s}' (expected glsl or msl)\n", .{args[i]});
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--entry")) {
            i += 1;
            if (i >= args.len) failExit("alloy: error: option '{s}' needs an entry point name\n", .{arg});
            entryPoint = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--local-size")) {
            i += 1;
            if (i >= args.len) failExit("alloy: error: option '{s}' needs a size like 8,8,1\n", .{arg});
            localSize = parseLocalSize(args[i]) orelse failExit("alloy: error: invalid local size '{s}'\n", .{args[i]});
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') {
            failExit("alloy: error: unknown option '{s}'\n", .{arg});
        }
        if (input != null) failExit("alloy: error: only one input file is supported\n", .{});
        input = arg;
    }

    const path = input orelse {
        std.debug.print("{s}", .{usageText});
        std.process.exit(1);
    };

    const source = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(32 * 1024 * 1024)) catch |err| {
        failExit("alloy: error: cannot read '{s}': {s}\n", .{ path, @errorName(err) });
    };

    var dummyMap = diag.SourceMap{};
    var rep = diag.Reporter{ .sm = &dummyMap };
    var loaderCtx = LoaderCtx{ .io = io };
    const loader = compiler.IncludeLoader{ .ctx = &loaderCtx, .loadFn = LoaderCtx.load };

    const result = compiler.compileWithOptions(arena, path, source, loader, &rep, .{
        .target = target,
        .entry = entryPoint,
        .local_size = localSize,
        .check_only = checkOnly,
    }) catch |err| {
        if (err == error.CompileError) std.process.exit(1);
        failExit("alloy: error: {s}\n", .{@errorName(err)});
    };

    if (checkOnly) return;

    if (output) |outPath| {
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = outPath, .data = result }) catch |err| {
            failExit("alloy: error: cannot write '{s}': {s}\n", .{ outPath, @errorName(err) });
        };
    } else {
        var buf: [4096]u8 = undefined;
        var stdoutWriter = std.Io.File.stdout().writer(io, &buf);
        const w = &stdoutWriter.interface;
        try w.writeAll(result);
        try w.flush();
    }
}
