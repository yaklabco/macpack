// SPDX-License-Identifier: Apache-2.0

//! Sample app bundle for `zig build check-zip`.
//!
//!     zip-sample make <tree-dir> <out.zip>
//!         Build the sample tree under <tree-dir>/Sample.app and zip it.
//!     zip-sample verify <dir>
//!         Check that <dir>/Sample.app, as an extractor left it, matches the
//!         sample: contents, the executable bit, symlinks and a non-ASCII name.

const std = @import("std");
const macpack = @import("macpack");
const Io = std.Io;

const File = struct {
    path: []const u8,
    data: []const u8,
    executable: bool = false,
};

const Link = struct {
    path: []const u8,
    target: []const u8,
    /// A file to read through the link, and what it should hold.
    through: ?[]const u8 = null,
};

const info_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>CFBundleExecutable</key>
    \\    <string>sample</string>
    \\    <key>CFBundleIdentifier</key>
    \\    <string>co.yaklab.macpack.sample</string>
    \\    <key>CFBundlePackageType</key>
    \\    <string>APPL</string>
    \\</dict>
    \\</plist>
    \\
;

const kit_binary = "\xcf\xfa\xed\xfe framework binary \x00\x01\x02\x03\xff";

const dirs = [_][]const u8{
    "Sample.app/Contents/MacOS",
    "Sample.app/Contents/Resources/Localized/日本語.lproj",
    "Sample.app/Contents/Frameworks/Kit.framework/Versions/A/Resources",
};

const files = [_]File{
    .{ .path = "Sample.app/Contents/Info.plist", .data = info_plist },
    .{ .path = "Sample.app/Contents/PkgInfo", .data = "APPL????" },
    .{ .path = "Sample.app/Contents/MacOS/sample", .data = "#!/bin/sh\necho hello from sample\n", .executable = true },
    .{ .path = "Sample.app/Contents/Resources/Résumé.txt", .data = "café, naïve, smörgåsbord\n" },
    .{ .path = "Sample.app/Contents/Resources/Localized/日本語.lproj/Localizable.strings", .data = "\"hello\" = \"こんにちは\";\n" },
    .{ .path = "Sample.app/Contents/Resources/empty", .data = "" },
    .{ .path = "Sample.app/Contents/Frameworks/Kit.framework/Versions/A/Kit", .data = kit_binary, .executable = true },
    .{ .path = "Sample.app/Contents/Frameworks/Kit.framework/Versions/A/Resources/Info.plist", .data = info_plist },
};

/// The usual framework layout: top-level links into Versions/Current.
const links = [_]Link{
    .{ .path = "Sample.app/Contents/Frameworks/Kit.framework/Versions/Current", .target = "A" },
    .{ .path = "Sample.app/Contents/Frameworks/Kit.framework/Kit", .target = "Versions/Current/Kit", .through = kit_binary },
    .{ .path = "Sample.app/Contents/Frameworks/Kit.framework/Resources", .target = "Versions/Current/Resources" },
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    if (args.len == 4 and std.mem.eql(u8, args[1], "make")) {
        try make(io, init.gpa, args[2], args[3]);
        return 0;
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "verify")) {
        return verify(io, arena, args[2]);
    }
    std.debug.print("usage: zip-sample make <tree-dir> <out.zip> | verify <dir>\n", .{});
    return 2;
}

fn make(io: Io, gpa: std.mem.Allocator, tree_path: []const u8, zip_path: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, tree_path);
    var tree = try cwd.openDir(io, tree_path, .{});
    defer tree.close(io);
    // The build may run this again into the same directory, such as one a
    // restored cache left behind. Start from an empty tree.
    try tree.deleteTree(io, "Sample.app");

    for (dirs) |d| try tree.createDirPath(io, d);
    for (files) |f| {
        const mode: std.posix.mode_t = if (f.executable) 0o755 else 0o644;
        try tree.writeFile(io, .{ .sub_path = f.path, .data = f.data, .flags = .{ .permissions = .fromMode(mode) } });
    }
    for (links) |l| try tree.symLink(io, l.target, l.path, .{});

    const file = try cwd.createFile(io, zip_path, .{});
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var fw = file.writer(io, &buf);
    var zw: macpack.zip.Writer = try .init(gpa, &fw.interface, .{});
    defer zw.deinit();
    try zw.addTree(io, tree, "Sample.app", "Sample.app");
    try zw.finish();
    try fw.interface.flush();
}

fn verify(io: Io, arena: std.mem.Allocator, root_path: []const u8) !u8 {
    var root = try Io.Dir.cwd().openDir(io, root_path, .{});
    defer root.close(io);
    var failures: usize = 0;

    for (dirs) |d| {
        const stat = statNoFollow(io, root, d) orelse {
            failures += fail("{s}: missing", .{d});
            continue;
        };
        if (stat.kind != .directory) failures += fail("{s}: is a {t}, not a directory", .{ d, stat.kind });
    }

    for (files) |f| {
        const stat = statNoFollow(io, root, f.path) orelse {
            failures += fail("{s}: missing", .{f.path});
            continue;
        };
        if (stat.kind != .file) {
            failures += fail("{s}: is a {t}, not a file", .{ f.path, stat.kind });
            continue;
        }
        const mode = stat.permissions.toMode();
        if ((mode & 0o100 != 0) != f.executable) {
            failures += fail("{s}: mode {o}, executable should be {}", .{ f.path, mode, f.executable });
        }
        const data = root.readFileAlloc(io, f.path, arena, .limited(1 << 20)) catch |err| {
            failures += fail("{s}: cannot read: {t}", .{ f.path, err });
            continue;
        };
        if (!std.mem.eql(u8, data, f.data)) failures += fail("{s}: contents differ", .{f.path});
    }

    for (links) |l| {
        const stat = statNoFollow(io, root, l.path) orelse {
            failures += fail("{s}: missing", .{l.path});
            continue;
        };
        if (stat.kind != .sym_link) {
            failures += fail("{s}: is a {t}, not a symlink", .{ l.path, stat.kind });
            continue;
        }
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const len = root.readLink(io, l.path, &buf) catch |err| {
            failures += fail("{s}: cannot read the link: {t}", .{ l.path, err });
            continue;
        };
        const target = buf[0..len];
        if (!std.mem.eql(u8, target, l.target)) {
            failures += fail("{s}: points at {s}, not {s}", .{ l.path, target, l.target });
        }
        if (l.through) |expected| {
            const data = root.readFileAlloc(io, l.path, arena, .limited(1 << 20)) catch |err| {
                failures += fail("{s}: cannot read through the link: {t}", .{ l.path, err });
                continue;
            };
            if (!std.mem.eql(u8, data, expected)) failures += fail("{s}: contents through the link differ", .{l.path});
        }
    }

    if (failures > 0) {
        std.debug.print("{d} problem(s) in {s}\n", .{ failures, root_path });
        return 1;
    }
    std.debug.print("{s}: {d} directories, {d} files and {d} symlinks as expected\n", .{ root_path, dirs.len, files.len, links.len });
    return 0;
}

fn statNoFollow(io: Io, dir: Io.Dir, path: []const u8) ?Io.File.Stat {
    return dir.statFile(io, path, .{ .follow_symlinks = false }) catch null;
}

fn fail(comptime fmt: []const u8, args: anytype) usize {
    std.debug.print(fmt ++ "\n", args);
    return 1;
}
