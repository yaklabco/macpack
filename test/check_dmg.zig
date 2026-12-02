// SPDX-License-Identifier: Apache-2.0

//! The program behind `zig build check-dmg`. It assembles a sample app
//! bundle around a real executable, turns it into a disk image with
//! `dmg.create`, and has independent tools judge the image.
//!
//! On Linux, 7-Zip tests the image and extracts its HFS+ partition, which
//! must pass `fsck.hfsplus -fn`. 7-Zip then reads the partition back, and
//! every name, mode, file and link target must match the app.
//!
//! On macOS, `hdiutil` verifies and mounts the image. The volume must have
//! the right name, a link to /Applications and an intact app. `ditto`
//! copies the app out and its executable must run. `fsck_hfs -fn` checks
//! the volume. Last, the image is signed ad hoc with `codesign`, which must
//! accept the signature, and `hdiutil` must verify the signed image too.
//!
//! A tool that is missing is an error, never a skip.
//!
//! Usage: check-dmg <work-dir> <executable>

const std = @import("std");
const builtin = @import("builtin");
const dmg = @import("macpack").dmg;

const Io = std.Io;
const Allocator = std.mem.Allocator;

const volume_name = "Sample";
const app_name = "Sample.app";
const exe_name = "Sample";

const info_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>CFBundleExecutable</key>
    \\    <string>Sample</string>
    \\    <key>CFBundleIdentifier</key>
    \\    <string>dev.macpack.sample</string>
    \\    <key>CFBundleName</key>
    \\    <string>Sample</string>
    \\    <key>CFBundlePackageType</key>
    \\    <string>APPL</string>
    \\    <key>CFBundleShortVersionString</key>
    \\    <string>1.0</string>
    \\    <key>LSUIElement</key>
    \\    <true/>
    \\</dict>
    \\</plist>
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: check-dmg <work-dir> <executable>\n", .{});
        return 2;
    }
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, args[1]);
    var ctx: Context = .{
        .io = io,
        .gpa = init.gpa,
        .arena = arena,
        // Tools get absolute paths, so none depends on its working directory.
        .work = try cwd.realPathFileAlloc(io, args[1], arena),
    };

    run(&ctx, args[2]) catch |err| switch (err) {
        error.CheckFailed => return 1,
        else => |e| return e,
    };
    std.debug.print("check-dmg: OK\n", .{});
    return 0;
}

fn run(ctx: *Context, exe_path: []const u8) !void {
    switch (builtin.os.tag) {
        .linux, .macos => {},
        else => return fail("no disk image tools are known for {t}", .{builtin.os.tag}),
    }

    const exe = try Io.Dir.cwd().readFileAlloc(ctx.io, exe_path, ctx.arena, .limited(64 << 20));
    try ctx.remove("src");
    try makeApp(ctx, exe);
    var app = try Io.Dir.cwd().openDir(ctx.io, try ctx.path("src/" ++ app_name), .{ .iterate = true });
    defer app.close(ctx.io);
    const want = try walk(ctx, app);
    std.debug.print("check-dmg: the sample app has {d} entries\n", .{want.len});

    const image = try ctx.path("Sample.dmg");
    {
        const file = try Io.Dir.cwd().createFile(ctx.io, image, .{});
        defer file.close(ctx.io);
        var buf: [64 * 1024]u8 = undefined;
        var fw = file.writer(ctx.io, &buf);
        try dmg.create(ctx.gpa, ctx.io, &fw.interface, app, .{ .volume_name = volume_name, .app_name = app_name });
        try fw.interface.flush();
    }
    const bytes = try ctx.readFile("Sample.dmg");
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    std.debug.print("check-dmg: wrote Sample.dmg, {d} bytes, sha256 {x}\n", .{ bytes.len, &digest });

    switch (builtin.os.tag) {
        .linux => try checkOnLinux(ctx, want),
        .macos => try checkOnMacos(ctx, want),
        else => unreachable,
    }
}

/// Build the sample bundle in `src/Sample.app`: the executable, an
/// Info.plist, resources in nested folders, a link, a framework with its
/// version links, and a signature folder. Every mode is set outright,
/// since creation modes pass through the umask.
fn makeApp(ctx: *Context, exe: []const u8) !void {
    const io = ctx.io;
    var dir = try Io.Dir.cwd().createDirPathOpen(io, try ctx.path("src/" ++ app_name), .{});
    defer dir.close(io);

    const fw = "Contents/Frameworks/Kit.framework";
    try dir.createDirPath(io, "Contents/MacOS");
    try dir.createDirPath(io, "Contents/Resources/en.lproj");
    try dir.createDirPath(io, fw ++ "/Versions/A/Resources");
    try dir.createDirPath(io, "Contents/_CodeSignature");
    try dir.writeFile(io, .{ .sub_path = "Contents/Info.plist", .data = info_plist });
    try dir.writeFile(io, .{ .sub_path = "Contents/PkgInfo", .data = "APPL????" });
    try dir.writeFile(io, .{ .sub_path = "Contents/MacOS/" ++ exe_name, .data = exe });
    try dir.writeFile(io, .{ .sub_path = "Contents/Resources/greeting.txt", .data = "Hello from the sample app.\n" });
    try dir.writeFile(io, .{ .sub_path = "Contents/Resources/en.lproj/InfoPlist.strings", .data = "\"CFBundleName\" = \"Sample\";\n" });
    try dir.writeFile(io, .{ .sub_path = fw ++ "/Versions/A/Kit", .data = exe[0..@min(exe.len, 4096)] });
    try dir.writeFile(io, .{ .sub_path = fw ++ "/Versions/A/Resources/Info.plist", .data = "<plist version=\"1.0\"><dict/></plist>\n" });
    try dir.writeFile(io, .{ .sub_path = "Contents/_CodeSignature/CodeResources", .data = "<plist version=\"1.0\"><dict/></plist>\n" });
    try dir.symLink(io, "greeting.txt", "Contents/Resources/hello.txt", .{});
    try dir.symLink(io, "A", fw ++ "/Versions/Current", .{ .is_directory = true });
    try dir.symLink(io, "Versions/Current/Kit", fw ++ "/Kit", .{});
    try dir.symLink(io, "Versions/Current/Resources", fw ++ "/Resources", .{ .is_directory = true });

    const modes = [_]struct { []const u8, u16 }{
        .{ ".", 0o755 },
        .{ "Contents", 0o755 },
        .{ "Contents/Info.plist", 0o644 },
        .{ "Contents/PkgInfo", 0o644 },
        .{ "Contents/MacOS", 0o755 },
        .{ "Contents/MacOS/" ++ exe_name, 0o755 },
        .{ "Contents/Resources", 0o755 },
        .{ "Contents/Resources/greeting.txt", 0o644 },
        .{ "Contents/Resources/en.lproj", 0o755 },
        .{ "Contents/Resources/en.lproj/InfoPlist.strings", 0o644 },
        .{ "Contents/Frameworks", 0o755 },
        .{ fw, 0o755 },
        .{ fw ++ "/Versions", 0o755 },
        .{ fw ++ "/Versions/A", 0o755 },
        .{ fw ++ "/Versions/A/Kit", 0o755 },
        .{ fw ++ "/Versions/A/Resources", 0o755 },
        .{ fw ++ "/Versions/A/Resources/Info.plist", 0o644 },
        .{ "Contents/_CodeSignature", 0o755 },
        .{ "Contents/_CodeSignature/CodeResources", 0o644 },
    };
    for (modes) |entry| try dir.setFilePermissions(io, entry[0], .fromMode(entry[1]), .{});
}

/// One entry of an app, as found on disk.
const Entry = struct {
    /// Relative to the app, with '/' between names.
    path: []const u8,
    kind: Kind,
    mode: u12,
    /// A file's contents or a link's target.
    data: []const u8 = "",

    const Kind = enum { dir, file, link };
};

/// Every entry under `dir`, sorted by name within each folder. Links are
/// not followed.
fn walk(ctx: *Context, dir: Io.Dir) ![]const Entry {
    var list: std.ArrayList(Entry) = .empty;
    try walkInto(ctx, dir, "", &list);
    return list.items;
}

fn walkInto(ctx: *Context, dir: Io.Dir, prefix: []const u8, list: *std.ArrayList(Entry)) !void {
    const io = ctx.io;
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| try names.append(ctx.arena, try ctx.arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    for (names.items) |name| {
        const path = if (prefix.len == 0) name else try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ prefix, name });
        const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
        const mode: u12 = @truncate(stat.permissions.toMode());
        switch (stat.kind) {
            .directory => {
                try list.append(ctx.arena, .{ .path = path, .kind = .dir, .mode = mode });
                var sub = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
                defer sub.close(io);
                try walkInto(ctx, sub, path, list);
            },
            .file => try list.append(ctx.arena, .{
                .path = path,
                .kind = .file,
                .mode = mode,
                .data = try dir.readFileAlloc(io, name, ctx.arena, .unlimited),
            }),
            .sym_link => {
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const len = try dir.readLink(io, name, &buf);
                // A link's own mode differs between hosts, so it is not
                // compared. macpack writes 0755.
                try list.append(ctx.arena, .{ .path = path, .kind = .link, .mode = 0o755, .data = try ctx.arena.dupe(u8, buf[0..len]) });
            },
            else => return fail("{s}: unexpected {t}", .{ path, stat.kind }),
        }
    }
}

/// Check that `dir` holds exactly the entries in `want`.
fn expectSameApp(ctx: *Context, what: []const u8, want: []const Entry, dir: Io.Dir) !void {
    const got = try walk(ctx, dir);
    for (want, 0..) |w, i| {
        if (i >= got.len) return fail("{s}: {s}: missing", .{ what, w.path });
        const g = got[i];
        if (!std.mem.eql(u8, w.path, g.path)) return fail("{s}: expected {s}, found {s}", .{ what, w.path, g.path });
        if (w.kind != g.kind) return fail("{s}: {s}: expected a {t}, found a {t}", .{ what, w.path, w.kind, g.kind });
        if (w.kind != .link and w.mode != g.mode) return fail("{s}: {s}: mode {o}, expected {o}", .{ what, w.path, g.mode, w.mode });
        if (!std.mem.eql(u8, w.data, g.data)) return fail("{s}: {s}: contents differ", .{ what, w.path });
    }
    if (got.len > want.len) return fail("{s}: {s}: not in the app", .{ what, got[want.len].path });
    std.debug.print("check-dmg: {s}: all {d} entries match the app\n", .{ what, want.len });
}

fn checkOnLinux(ctx: *Context, want: []const Entry) !void {
    const tested = try ctx.run(&.{ "7z", "t", "Sample.dmg" });
    if (std.mem.indexOf(u8, tested, "Everything is Ok") == null) return fail("7z t did not pass the image", .{});

    // -tdmg extracts the partition as one file instead of opening the
    // volume inside it.
    try ctx.remove("partition");
    _ = try ctx.run(&.{ "7z", "x", "-y", "-tdmg", "-opartition", "Sample.dmg" });
    var dir = try Io.Dir.cwd().openDir(ctx.io, try ctx.path("partition"), .{ .iterate = true });
    defer dir.close(ctx.io);
    var it = dir.iterate();
    var found: ?[]const u8 = null;
    while (try it.next(ctx.io)) |entry| {
        if (found != null) return fail("7z extracted more than one partition", .{});
        found = try ctx.arena.dupe(u8, entry.name);
    }
    const hfs = try std.fs.path.join(ctx.arena, &.{ ctx.work, "partition", found orelse return fail("7z extracted nothing", .{}) });

    const fsck = try ctx.spawn(&.{ "fsck.hfsplus", "-fn", hfs });
    const fsck_out = try std.mem.concat(ctx.arena, u8, &.{ fsck.stdout, fsck.stderr });
    std.debug.print("{s}", .{fsck_out});
    if (std.mem.indexOf(u8, fsck_out, "Can't get device block size") != null) {
        return fail(
            \\this fsck.hfsplus only checks block devices, and the partition is a file.
            \\hfsprogs 540.1 (Debian, Ubuntu) and 332.25 (nixpkgs 24.05) check files.
        , .{});
    }
    try ctx.expectSuccess(fsck, "fsck.hfsplus");
    if (std.mem.indexOf(u8, fsck_out, "appears to be OK") == null) return fail("fsck.hfsplus did not report a clean volume", .{});
    std.debug.print("check-dmg: fsck.hfsplus: the volume appears to be OK\n", .{});

    // Read the volume back with 7-Zip: its listing gives each entry's mode,
    // and `e -so` gives a file's contents or a link's target.
    const listing = try ctx.runQuiet(&.{ "7z", "l", "-slt", hfs });
    var modes: std.StringHashMapUnmanaged([]const u8) = .empty;
    const marker = "\n----------\n";
    const start = std.mem.indexOf(u8, listing, marker) orelse return fail("7z l -slt listed nothing", .{});
    var path: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, listing[start + marker.len ..], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Path = ")) path = line["Path = ".len..];
        if (std.mem.startsWith(u8, line, "Mode = ")) try modes.put(ctx.arena, path orelse continue, line["Mode = ".len..]);
    }

    const link = volume_name ++ "/Applications";
    const all = try ctx.arena.alloc(Entry, want.len + 2);
    all[0] = .{ .path = volume_name ++ "/" ++ app_name, .kind = .dir, .mode = 0o755 };
    for (want, all[1 .. want.len + 1]) |w, *a| {
        a.* = w;
        a.path = try std.fmt.allocPrint(ctx.arena, "{s}/{s}/{s}", .{ volume_name, app_name, w.path });
    }
    all[want.len + 1] = .{ .path = link, .kind = .link, .mode = 0o755, .data = "/Applications" };

    for (all) |w| {
        const listed = modes.fetchRemove(w.path) orelse return fail("7z: {s}: missing", .{w.path});
        const mode = modeString(w.kind, w.mode);
        if (!std.mem.eql(u8, &mode, listed.value)) return fail("7z: {s}: mode {s}, expected {s}", .{ w.path, listed.value, &mode });
        if (w.kind == .dir) continue;
        const data = try ctx.runQuiet(&.{ "7z", "e", "-so", hfs, w.path });
        if (!std.mem.eql(u8, w.data, data)) return fail("7z: {s}: contents differ", .{w.path});
    }
    _ = modes.remove(volume_name);
    var extra = modes.keyIterator();
    if (extra.next()) |p| return fail("7z: {s}: not in the app", .{p.*});
    std.debug.print("check-dmg: 7z: the volume holds the app and the link to /Applications, all {d} entries intact\n", .{all.len});
}

/// A mode as `ls -l` and 7-Zip print it.
fn modeString(kind: Entry.Kind, mode: u12) [10]u8 {
    var s: [10]u8 = "----------".*;
    s[0] = switch (kind) {
        .dir => 'd',
        .file => '-',
        .link => 'l',
    };
    for ("rwxrwxrwx", 0..) |letter, i| {
        if (mode & (@as(u12, 0o400) >> @intCast(i)) != 0) s[1 + i] = letter;
    }
    return s;
}

fn checkOnMacos(ctx: *Context, want: []const Entry) !void {
    _ = try ctx.run(&.{ "/usr/bin/hdiutil", "verify", "Sample.dmg" });

    const mount_point = try ctx.path("mnt");
    try ctx.remove("mnt");
    try Io.Dir.cwd().createDirPath(ctx.io, mount_point);
    const attach = try ctx.run(&.{ "/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount_point, "Sample.dmg" });
    // hdiutil may print other lines first, such as the checksum it
    // expected. The image has no partition map, so one device is named:
    // the volume itself.
    var words = std.mem.tokenizeAny(u8, attach, " \t\r\n");
    const device = while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "/dev/disk")) break word;
    } else "";
    if (!std.mem.startsWith(u8, device, "/dev/disk")) return fail("hdiutil attach did not name a device", .{});
    var attached = true;
    defer if (attached) {
        _ = ctx.run(&.{ "/usr/bin/hdiutil", "detach", "-force", device }) catch {};
    };

    const info = try ctx.run(&.{ "/usr/sbin/diskutil", "info", device });
    if (!hasField(info, "Volume Name:", volume_name)) return fail("the volume is not named {s}", .{volume_name});
    if (!hasField(info, "File System Personality:", "HFS+")) return fail("the volume is not plain HFS+", .{});

    {
        var mnt = try Io.Dir.cwd().openDir(ctx.io, mount_point, .{ .iterate = true });
        defer mnt.close(ctx.io);

        // The root holds the app and the link, and nothing else.
        var it = mnt.iterate();
        var count: usize = 0;
        while (try it.next(ctx.io)) |entry| {
            count += 1;
            if (!std.mem.eql(u8, entry.name, app_name) and !std.mem.eql(u8, entry.name, "Applications")) {
                return fail("the volume root holds {s}", .{entry.name});
            }
        }
        if (count != 2) return fail("the volume root holds {d} entries, expected 2", .{count});

        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const target = buf[0..try mnt.readLink(ctx.io, "Applications", &buf)];
        if (!std.mem.eql(u8, target, "/Applications")) return fail("Applications links to {s}", .{target});
        std.debug.print("check-dmg: Applications -> {s}\n", .{target});

        var app = try mnt.openDir(ctx.io, app_name, .{ .iterate = true });
        defer app.close(ctx.io);
        const app_stat = try mnt.statFile(ctx.io, app_name, .{ .follow_symlinks = false });
        if (@as(u12, @truncate(app_stat.permissions.toMode())) != 0o755) return fail("{s} is not mode 755", .{app_name});
        try expectSameApp(ctx, "mounted volume", want, app);
    }

    // Copy the app off the volume as a user would, and run it.
    try ctx.remove("copied");
    const copied = try ctx.path("copied/" ++ app_name);
    _ = try ctx.run(&.{ "/usr/bin/ditto", try std.fs.path.join(ctx.arena, &.{ mount_point, app_name }), copied });
    {
        var app = try Io.Dir.cwd().openDir(ctx.io, copied, .{ .iterate = true });
        defer app.close(ctx.io);
        try expectSameApp(ctx, "ditto copy", want, app);
    }
    const ran = try ctx.spawn(&.{try std.fs.path.join(ctx.arena, &.{ copied, "Contents/MacOS", exe_name })});
    try ctx.expectSuccess(ran, exe_name);
    if (std.mem.indexOf(u8, ran.stderr, "hello from ") == null) return fail("the copied app printed: {s}", .{ran.stderr});
    std.debug.print("check-dmg: the copied app ran: {s}", .{ran.stderr});

    // fsck_hfs wants the volume unmounted. The disk stays attached.
    _ = try ctx.run(&.{ "/usr/sbin/diskutil", "unmount", mount_point });
    const raw_device = try std.fmt.allocPrint(ctx.arena, "/dev/r{s}", .{device["/dev/".len..]});
    const fsck = try ctx.spawn(&.{ "/sbin/fsck_hfs", "-fn", raw_device });
    std.debug.print("{s}{s}", .{ fsck.stdout, fsck.stderr });
    try ctx.expectSuccess(fsck, "fsck_hfs");
    if (std.mem.indexOf(u8, fsck.stdout, "appears to be OK") == null and
        std.mem.indexOf(u8, fsck.stderr, "appears to be OK") == null)
    {
        return fail("fsck_hfs did not report a clean volume", .{});
    }
    std.debug.print("check-dmg: fsck_hfs: the volume appears to be OK\n", .{});
    _ = try ctx.run(&.{ "/usr/bin/hdiutil", "detach", device });
    attached = false;

    // The release signs the image. Sign a copy ad hoc, which needs no
    // identity, and check that the signature and the image both hold.
    try ctx.remove("Sample-signed.dmg");
    try Io.Dir.cwd().copyFile(try ctx.path("Sample.dmg"), Io.Dir.cwd(), try ctx.path("Sample-signed.dmg"), ctx.io, .{});
    _ = try ctx.run(&.{ "/usr/bin/codesign", "--sign", "-", "Sample-signed.dmg" });
    _ = try ctx.run(&.{ "/usr/bin/codesign", "--verify", "--verbose=2", "Sample-signed.dmg" });
    _ = try ctx.run(&.{ "/usr/bin/codesign", "--display", "--verbose=2", "Sample-signed.dmg" });
    _ = try ctx.run(&.{ "/usr/bin/hdiutil", "verify", "Sample-signed.dmg" });
    std.debug.print("check-dmg: the image takes an ad hoc signature and still verifies\n", .{});
}

/// Whether `diskutil info` output has a line `name   value`.
fn hasField(info: []const u8, name: []const u8, value: []const u8) bool {
    var lines = std.mem.splitScalar(u8, info, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, name)) continue;
        if (std.mem.eql(u8, std.mem.trim(u8, trimmed[name.len..], " \t"), value)) return true;
    }
    return false;
}

fn fail(comptime fmt: []const u8, args: anytype) error{CheckFailed} {
    std.debug.print("check-dmg: FAILED: " ++ fmt ++ "\n", args);
    return error.CheckFailed;
}

const Context = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    /// Absolute path of a directory this check owns.
    work: []const u8,

    fn path(ctx: *Context, name: []const u8) ![]u8 {
        return std.fs.path.join(ctx.arena, &.{ ctx.work, name });
    }

    fn readFile(ctx: *Context, name: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(ctx.io, try ctx.path(name), ctx.arena, .unlimited);
    }

    /// Remove `name` if it exists, so a rerun starts clean.
    fn remove(ctx: *Context, name: []const u8) !void {
        try Io.Dir.cwd().deleteTree(ctx.io, try ctx.path(name));
    }

    /// Run a command that must succeed, print it and its output, and
    /// return its stdout.
    fn run(ctx: *Context, argv: []const []const u8) ![]u8 {
        const r = try ctx.spawn(argv);
        std.debug.print("{s}", .{r.stdout});
        try ctx.expectSuccess(r, argv[0]);
        return r.stdout;
    }

    /// Like `run`, but print only the command, for output that is data.
    fn runQuiet(ctx: *Context, argv: []const []const u8) ![]u8 {
        const r = try ctx.spawn(argv);
        try ctx.expectSuccess(r, argv[0]);
        return r.stdout;
    }

    /// Run a command in the work directory, whatever its exit status.
    fn spawn(ctx: *Context, argv: []const []const u8) !std.process.RunResult {
        std.debug.print("$", .{});
        for (argv) |a| std.debug.print(" {s}", .{a});
        std.debug.print("\n", .{});
        return std.process.run(ctx.arena, ctx.io, .{
            .argv = argv,
            .cwd = .{ .path = ctx.work },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
        }) catch |err| switch (err) {
            error.FileNotFound => return fail("cannot find '{s}'. This check needs it and does not skip. {s}", .{ argv[0], installHint(argv[0]) }),
            else => |e| return e,
        };
    }

    fn expectSuccess(_: *Context, r: std.process.RunResult, tool: []const u8) !void {
        if (r.term.success()) return;
        return fail("{s} failed ({any}):\n{s}{s}", .{ tool, r.term, r.stdout, r.stderr });
    }
};

fn installHint(tool: []const u8) []const u8 {
    if (std.mem.eql(u8, tool, "7z")) return "Install p7zip (apt-get install p7zip-full, or nix shell nixpkgs#p7zip).";
    if (std.mem.eql(u8, tool, "fsck.hfsplus"))
        return "Install hfsprogs (apt-get install hfsprogs, or nix shell github:NixOS/nixpkgs/nixos-24.05#hfsprogs).";
    return "It ships with macOS.";
}
