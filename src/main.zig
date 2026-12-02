// SPDX-License-Identifier: Apache-2.0

//! The macpack command line tool.

const std = @import("std");
const macpack = @import("macpack");

const usage =
    \\usage: macpack fat -o <output> <thin-macho>...
    \\
    \\  fat   merge thin 64-bit Mach-O files into a universal binary
    \\
;

/// The most a thin slice may be. Real app binaries are far smaller.
const max_slice_size = 1 << 30;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    if (args.len >= 2 and std.mem.eql(u8, args[1], "fat")) {
        return fatCommand(io, arena, args[2..]);
    }
    return fail(io, "{s}", .{usage});
}

fn fatCommand(io: std.Io, arena: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    if (args.len < 3 or !std.mem.eql(u8, args[0], "-o")) return fail(io, "{s}", .{usage});
    const output = args[1];
    const inputs = args[2..];

    const cwd = std.Io.Dir.cwd();
    const thin = try arena.alloc([]const u8, inputs.len);
    for (inputs, thin) |path, *data| {
        data.* = cwd.readFileAlloc(io, path, arena, .limited(max_slice_size)) catch |err|
            return fail(io, "macpack fat: cannot read {s}: {t}\n", .{ path, err });
    }

    // Check everything before creating the output, so a bad input leaves no
    // partial file behind.
    _ = macpack.fat.plan(thin) catch |err|
        return fail(io, "macpack fat: {t}\n", .{err});

    const file = try cwd.createFile(io, output, .{ .permissions = .executable_file });
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var fw = file.writer(io, &buf);
    try macpack.fat.merge(&fw.interface, thin);
    try fw.interface.flush();
    return 0;
}

fn fail(io: std.Io, comptime fmt: []const u8, args: anytype) u8 {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
    return 2;
}
