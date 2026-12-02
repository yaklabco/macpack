// SPDX-License-Identifier: Apache-2.0

//! Assemble Demo.app. A build step cannot make symlinks with WriteFiles, so
//! this small host program lays the bundle out instead.
//!
//!     bundle <out-dir> <executable> <Info.plist>
//!
//! makes
//!
//!     <out-dir>/Demo.app/Contents/Info.plist
//!     <out-dir>/Demo.app/Contents/MacOS/demo
//!     <out-dir>/Demo.app/Contents/Resources/bin -> ../MacOS

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: bundle <out-dir> <executable> <Info.plist>\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();

    var out = try cwd.createDirPathOpen(io, args[1], .{});
    defer out.close(io);
    // The build may run this again into the same directory.
    try out.deleteTree(io, "Demo.app");
    try out.createDirPath(io, "Demo.app/Contents/MacOS");
    try out.createDirPath(io, "Demo.app/Contents/Resources");

    const exe = try cwd.readFileAlloc(io, args[2], arena, .limited(1 << 30));
    try out.writeFile(io, .{
        .sub_path = "Demo.app/Contents/MacOS/demo",
        .data = exe,
        .flags = .{ .permissions = .executable_file },
    });
    const plist = try cwd.readFileAlloc(io, args[3], arena, .limited(1 << 20));
    try out.writeFile(io, .{ .sub_path = "Demo.app/Contents/Info.plist", .data = plist });
    try out.symLink(io, "../MacOS", "Demo.app/Contents/Resources/bin", .{ .is_directory = true });
    return 0;
}
