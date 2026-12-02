// SPDX-License-Identifier: Apache-2.0

//! The macpack command line tool. Run `macpack --help` for its commands.

const std = @import("std");
const args = @import("cli/args.zig");
const commands = @import("cli/commands.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const cli_args = try arena.alloc([]const u8, argv.len -| 1);
    for (cli_args, argv[@min(1, argv.len)..]) |*dst, src| dst.* = src;

    var stderr_buf: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buf);
    defer stderr.interface.flush() catch {};

    var diag: args.Diagnostic = .{};
    const command = args.parse(arena, cli_args, &diag) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Usage => {
            const w = &stderr.interface;
            const name: []const u8 = if (diag.command) |c| @tagName(c) else "";
            const space: []const u8 = if (name.len > 0) " " else "";
            w.print("macpack{s}{s}: {f}\n{s}Run 'macpack{s}{s} --help' for more.\n", .{
                space, name, diag, args.synopsis(diag.command), space, name,
            }) catch {};
            return 2;
        },
    };

    const ctx: commands.Context = .{
        .io = io,
        .gpa = init.gpa,
        .cwd = std.Io.Dir.cwd(),
        .stderr = &stderr.interface,
    };
    return switch (command) {
        .help => |name| {
            var stdout_buf: [4096]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
            try stdout.interface.writeAll(args.help(name));
            try stdout.interface.flush();
            return 0;
        },
        .fat => |a| commands.fat(ctx, a),
        .zip => |a| commands.zip(ctx, a),
        .udif => |a| commands.udif(ctx, a),
        .dmg => |a| commands.dmg(ctx, a),
    };
}

test {
    _ = @import("cli/args.zig");
    _ = @import("cli/commands.zig");
}
