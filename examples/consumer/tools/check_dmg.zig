// SPDX-License-Identifier: Apache-2.0

//! Check Demo.dmg with Apple's tools, on macOS:
//!
//!     check_dmg <work-dir> <Demo.dmg>
//!
//! `hdiutil verify` checks the image. It is then attached read-only at
//! <work-dir>/mnt. Applications must link to /Applications, and the app's
//! executable must run from the volume, directly and through the bundle's
//! symlink. The image is detached before the program exits.

const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: check_dmg <work-dir> <Demo.dmg>\n", .{});
        return 2;
    }
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, args[1]);
    const work = try cwd.realPathFileAlloc(io, args[1], arena);
    const image = try cwd.realPathFileAlloc(io, args[2], arena);
    const mnt = try std.fs.path.join(arena, &.{ work, "mnt" });

    _ = try run(io, arena, &.{ "/usr/bin/hdiutil", "verify", image }) orelse return 1;

    // The build may run this again into the same directory.
    try cwd.deleteTree(io, mnt);
    try cwd.createDirPath(io, mnt);
    const attach = try run(io, arena, &.{ "/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mnt, image }) orelse return 1;
    // hdiutil may print other lines first, such as the checksum it
    // expected. The first device it names is the volume.
    var words = std.mem.tokenizeAny(u8, attach.stdout, " \t\r\n");
    const device = while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "/dev/disk")) break word;
    } else "";
    if (!std.mem.startsWith(u8, device, "/dev/disk")) {
        std.debug.print("check_dmg: hdiutil attach named no device\n", .{});
        return 1;
    }
    defer _ = run(io, arena, &.{ "/usr/bin/hdiutil", "detach", device }) catch {};

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const target = buf[0..try cwd.readLink(io, try std.fs.path.join(arena, &.{ mnt, "Applications" }), &buf)];
    if (!std.mem.eql(u8, target, "/Applications")) {
        std.debug.print("check_dmg: Applications links to {s}\n", .{target});
        return 1;
    }

    for ([_][]const u8{ "MacOS/demo", "Resources/bin/demo" }) |path| {
        const exe = try std.fs.path.join(arena, &.{ mnt, "Demo.app/Contents", path });
        const result = try run(io, arena, &.{exe}) orelse return 1;
        if (std.mem.indexOf(u8, result.stderr, "hello from ") == null) {
            std.debug.print("check_dmg: {s} printed: {s}\n", .{ exe, result.stderr });
            return 1;
        }
    }
    std.debug.print("check_dmg: Demo.dmg verifies, links to /Applications and runs\n", .{});
    return 0;
}

/// Run a command and echo its output. Null if it did not succeed.
fn run(io: Io, arena: std.mem.Allocator, argv: []const []const u8) !?std.process.RunResult {
    std.debug.print("$ {s}\n", .{try std.mem.join(arena, " ", argv)});
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
    });
    std.debug.print("{s}{s}", .{ result.stdout, result.stderr });
    if (!result.term.success()) {
        std.debug.print("check_dmg: {s} failed: {any}\n", .{ argv[0], result.term });
        return null;
    }
    return result;
}
