// SPDX-License-Identifier: Apache-2.0

//! The program behind `zig build check-hfsplus`. It writes sample HFS+
//! volume images into the directory named by its one argument, then has
//! real tools judge them.
//!
//! On Linux each image must pass `fsck.hfsplus -fn`, and what 7-Zip lists
//! and extracts from it must match the tree that went in. On macOS each
//! image is attached without mounting, must pass `fsck_hfs -fn`, and is
//! then mounted read-only and compared with the tree. Either way the
//! comparison covers names, contents, modes and link targets.
//!
//! A tool that is missing is an error, never a skip.

const std = @import("std");
const builtin = @import("builtin");
const hfsplus = @import("macpack").hfsplus;
const Tree = hfsplus.Tree;

const Error = error{CheckFailed} || std.mem.Allocator.Error;

/// How the volume is being read back, which decides how links and modes
/// are checked.
const Fidelity = union(enum) {
    /// Files and folders extracted by 7-Zip. Links and modes are read
    /// from the image with 7-Zip as well.
    extracted: SevenZip,
    /// The volume itself, mounted by macOS.
    mounted,
};

const SevenZip = struct {
    image: []const u8,
    volume_name: []const u8,
    /// The `Mode` that `7z l -slt` gives for each path in the image, such
    /// as "drwxr-xr-x".
    modes: std.StringHashMapUnmanaged([]const u8),

    /// Paths in the image start with the volume name.
    fn pathOf(z: *const SevenZip, arena: std.mem.Allocator, tree_path: []const u8) ![]const u8 {
        if (tree_path.len == 0) return z.volume_name;
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ z.volume_name, tree_path });
    }
};

const Check = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    out: std.Io.Dir,
    out_path: []const u8,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: check-hfsplus <output-dir>\n", .{});
        return 2;
    }
    const io = init.io;
    var out = try std.Io.Dir.cwd().createDirPathOpen(io, args[1], .{});
    defer out.close(io);
    // The tools get absolute paths, so none of them depends on its own
    // idea of the working directory.
    const out_path = try std.Io.Dir.cwd().realPathFileAlloc(io, args[1], arena);
    const c: Check = .{ .io = io, .arena = arena, .out = out, .out_path = out_path };

    run(c) catch |err| switch (err) {
        error.CheckFailed => return 1,
        else => |e| return e,
    };
    std.debug.print("check-hfsplus: all images verified\n", .{});
    return 0;
}

fn run(c: Check) !void {
    switch (builtin.os.tag) {
        .linux, .macos => {},
        else => return fail("no HFS+ verification tools are known for {t}", .{builtin.os.tag}),
    }

    // An app-like tree, made on disk and loaded back, so that the
    // directory loader is checked too.
    try c.out.deleteTree(c.io, "sample-src");
    try makeSampleDir(c);
    var sample_dir = try c.out.openDir(c.io, "sample-src", .{ .iterate = true });
    defer sample_dir.close(c.io);
    var sample = try Tree.fromDir(c.arena, c.io, sample_dir, .{});
    _ = try verify(c, "sample", &sample, .{ .volume_name = "Sample" });

    // The same tree with the smallest block size, which changes how many
    // blocks the volume headers take, and with some free space.
    _ = try verify(c, "sample-512", &sample, .{
        .volume_name = "Sample 512",
        .block_size = 512,
        .slack = 300 * 1024,
        .timestamp = 1_796_169_600, // 2026-12-02 UTC
        .utc_offset = -5 * 3600,
    });

    // Hundreds of entries, deep nesting and mixed-case names. This one is
    // built in memory: a case-insensitive host could not hold the names
    // that the next step needs.
    var large = try largeTree(c.arena, false);
    _ = try verify(c, "large", &large, .{ .volume_name = "Large" });

    // Thousands of entries with random names: every printable ASCII
    // character that is safe to extract, in upper and lower case, with
    // enough long names that the catalog needs two levels of index nodes.
    // fsck walks the whole B-tree and checks the order of its keys, so
    // this pits the name order used here against the real one.
    var random = try randomTree(c.arena);
    const depth = try verify(c, "random", &random, .{ .volume_name = "Random", .slack = 1 << 20 });
    if (depth < 3) return fail("random: catalog depth {d}, expected at least 3", .{depth});

    // Two names in one folder that differ only in case. A case-insensitive
    // HFS+ volume can hold one of them, so the writer must refuse.
    var clashing = try largeTree(c.arena, true);
    var diagnostic: hfsplus.Diagnostic = .{};
    if (hfsplus.Volume.init(c.arena, c.io, &clashing, .{ .diagnostic = &diagnostic })) |_| {
        return fail("a tree with names differing only in case was accepted", .{});
    } else |err| {
        if (err != error.DuplicateName) return fail("expected DuplicateName for a case clash, got {t}", .{err});
        const path = try clashing.pathAlloc(c.arena, diagnostic.node orelse
            return fail("DuplicateName did not say which entry clashed", .{}));
        if (!std.mem.endsWith(u8, path, "/ReadMe.TXT")) {
            return fail("DuplicateName blamed {s}, not the clashing ReadMe.TXT", .{path});
        }
        std.debug.print("check-hfsplus: case clash refused, as it must be: {s}\n", .{path});
    }
}

fn fail(comptime fmt: []const u8, args: anytype) error{CheckFailed} {
    std.debug.print("check-hfsplus: " ++ fmt ++ "\n", args);
    return error.CheckFailed;
}

/// Bytes that do not compress to nothing and differ from block to block.
fn noise(arena: std.mem.Allocator, len: usize, seed: u64) ![]u8 {
    const bytes = try arena.alloc(u8, len);
    var prng: std.Random.DefaultPrng = .init(seed);
    prng.random().bytes(bytes);
    return bytes;
}

fn makeSampleDir(c: Check) !void {
    const io = c.io;
    var dir = try c.out.createDirPathOpen(io, "sample-src", .{});
    defer dir.close(io);

    try dir.createDirPath(io, "Sample.app/Contents/MacOS");
    try dir.createDirPath(io, "Sample.app/Contents/Resources/Empty Folder");
    try dir.writeFile(io, .{
        .sub_path = "Sample.app/Contents/Info.plist",
        .data = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict/></plist>\n",
    });
    try dir.writeFile(io, .{ .sub_path = "Sample.app/Contents/PkgInfo", .data = "APPL????" });
    try dir.writeFile(io, .{
        .sub_path = "Sample.app/Contents/MacOS/sample",
        .data = try noise(c.arena, 150_001, 1),
    });
    try dir.writeFile(io, .{ .sub_path = "Sample.app/Contents/Resources/empty.txt", .data = "" });
    try dir.writeFile(io, .{
        .sub_path = "Sample.app/Contents/Resources/read-only.dat",
        .data = try noise(c.arena, 4096, 2),
    });
    try dir.writeFile(io, .{ .sub_path = "README.txt", .data = "Drag Sample to Applications.\n" });
    try dir.symLink(io, "/Applications", "Applications", .{ .is_directory = true });
    try dir.symLink(io, "MacOS/sample", "Sample.app/Contents/Current", .{});

    // Creation modes pass through the umask, so set every mode outright.
    const modes = [_]struct { []const u8, u16 }{
        .{ "Sample.app", 0o755 },
        .{ "Sample.app/Contents", 0o755 },
        .{ "Sample.app/Contents/Info.plist", 0o644 },
        .{ "Sample.app/Contents/PkgInfo", 0o644 },
        .{ "Sample.app/Contents/MacOS", 0o755 },
        .{ "Sample.app/Contents/MacOS/sample", 0o755 },
        .{ "Sample.app/Contents/Resources", 0o750 },
        .{ "Sample.app/Contents/Resources/Empty Folder", 0o700 },
        .{ "Sample.app/Contents/Resources/empty.txt", 0o600 },
        .{ "Sample.app/Contents/Resources/read-only.dat", 0o444 },
        .{ "README.txt", 0o664 },
    };
    for (modes) |entry| try dir.setFilePermissions(io, entry[0], .fromMode(entry[1]), .{});
    try c.out.setFilePermissions(io, "sample-src", .fromMode(0o755), .{});
}

/// Padding for the long names.
const long_tail: [200]u8 = @splat('n');

/// 40 folders and 624 files. Sixteen of the folders nest inside one
/// another. Names mix upper and lower case, so that byte order and catalog
/// order disagree, and some are long enough to stretch the catalog keys.
fn largeTree(arena: std.mem.Allocator, with_case_clash: bool) !Tree {
    var tree: Tree = try .init(arena);
    const sizes = [_]usize{ 0, 1, 511, 512, 4095, 4096, 4097, 20_000 };
    var seed: u64 = 100;

    var parent: Tree.Id = .root;
    for (0..40) |d| {
        // Folders 0 to 15 form a chain. The rest sit in the root.
        if (d >= 16) parent = .root;
        const dir_name = try std.fmt.allocPrint(arena, "{s}-{d:0>2}", .{ if (d % 3 == 0) "Folder" else "folder", d });
        parent = try tree.addDir(parent, dir_name, if (d % 5 == 0) .{ .mode = 0o700 } else .dir);

        const files: usize = if (d < 16) 9 else 20;
        for (0..files) |f| {
            const stem = switch (f % 4) {
                0 => "Item",
                1 => "item",
                2 => "ITEM",
                else => "_item",
            };
            const name = if (f % 7 == 3)
                try std.fmt.allocPrint(arena, "{s}-{d:0>2}-{s}.dat", .{ stem, f, &long_tail })
            else
                try std.fmt.allocPrint(arena, "{s}-{d:0>2}.dat", .{ stem, f });
            seed += 1;
            const bytes = try noise(arena, sizes[(d + f) % sizes.len], seed);
            _ = try tree.addFile(parent, name, .{ .bytes = bytes }, if (f % 6 == 0) .executable else .file);
        }
        // The same name in every folder, in a case that varies from one
        // folder to the next. That is allowed.
        _ = try tree.addFile(parent, if (d % 2 == 0) "README.txt" else "readme.TXT", .{ .bytes = "read me\n" }, .file);
        if (d % 4 == 0) _ = try tree.addSymlink(parent, "Link", "README.txt", .symlink);
        if (with_case_clash and d == 21) {
            _ = try tree.addFile(parent, "ReadMe.TXT", .{ .bytes = "clash\n" }, .file);
        }
    }
    return tree;
}

/// Characters for random names. Left out: '/' and NUL, which no name can
/// hold, ':', which HFS+ stores as '/', and the characters that 7-Zip or a
/// shell-minded tool might treat as a wildcard, a quote or a separator.
const name_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 !#$%&'()+,-.;=@[]^_`{}~";

/// 3000 files with random names and sizes in 60 folders, some of them
/// nested, from a fixed seed. One file in five has a name of 200 to 255
/// characters.
fn randomTree(arena: std.mem.Allocator) !Tree {
    var tree: Tree = try .init(arena);
    var prng: std.Random.DefaultPrng = .init(0x6d61_6370_6163_6b00);
    const random = prng.random();

    var folders: std.ArrayList(Tree.Id) = .empty;
    try folders.append(arena, .root);
    // Names already taken in each folder, folded to lower case, so that no
    // two entries of a folder differ only in case.
    var taken: std.StringHashMapUnmanaged(void) = .empty;

    var made: usize = 0;
    while (made < 3060) {
        const parent = folders.items[random.uintLessThan(usize, folders.items.len)];
        const len: usize = if (random.uintLessThan(u8, 5) == 0)
            random.intRangeAtMost(usize, 200, 255)
        else
            random.intRangeAtMost(usize, 1, 40);
        const name = try arena.alloc(u8, len);
        for (name) |*ch| ch.* = name_alphabet[random.uintLessThan(usize, name_alphabet.len)];
        // 7-Zip tidies names that start or end with a space or a dot when
        // it extracts them, so such names cannot be compared.
        if (std.mem.indexOfScalar(u8, " .", name[0]) != null) continue;
        if (std.mem.indexOfScalar(u8, " .", name[len - 1]) != null) continue;

        const key = try std.fmt.allocPrint(arena, "{d}/{s}", .{ @backingInt(parent), name });
        _ = std.ascii.lowerString(key, key);
        if (taken.contains(key)) continue;
        try taken.put(arena, key, {});

        if (made % 51 == 0) {
            try folders.append(arena, try tree.addDir(parent, name, .dir));
        } else {
            const bytes = try noise(arena, random.uintLessThan(usize, 300), made);
            _ = try tree.addFile(parent, name, .{ .bytes = bytes }, if (made % 2 == 0) .file else .executable);
        }
        made += 1;
    }
    _ = try tree.addSymlink(.root, "link to nowhere", "../outside the volume", .symlink);
    return tree;
}

/// Write the image for `tree` and check it with the host's tools. Returns
/// the depth of the catalog B-tree.
fn verify(c: Check, comptime name: []const u8, tree: *const Tree, options: hfsplus.Options) !u16 {
    const file_name = name ++ ".hfs";
    var volume: hfsplus.Volume = try .init(c.arena, c.io, tree, options);
    defer volume.deinit();
    {
        const file = try c.out.createFile(c.io, file_name, .{});
        defer file.close(c.io);
        var buf: [64 * 1024]u8 = undefined;
        var fw = file.writer(c.io, &buf);
        try volume.write(c.io, &fw.interface);
        try fw.interface.flush();
    }
    const image = try std.fs.path.join(c.arena, &.{ c.out_path, file_name });
    // The digest shows in the CI log whether two hosts wrote the same bytes.
    const bytes = try c.out.readFileAlloc(c.io, file_name, c.arena, .unlimited);
    if (bytes.len != volume.size()) {
        return fail("{s}: wrote {d} bytes, but the volume said {d}", .{ name, bytes.len, volume.size() });
    }
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    std.debug.print("check-hfsplus: wrote {s}, {d} bytes, sha256 {x}\n", .{ file_name, bytes.len, &digest });

    switch (builtin.os.tag) {
        .linux => try verifyOnLinux(c, name, image, tree, options.volume_name),
        .macos => try verifyOnMacos(c, name, image, tree),
        else => unreachable,
    }
    return volume.catalog.depth();
}

fn verifyOnLinux(
    c: Check,
    comptime name: []const u8,
    image: []const u8,
    tree: *const Tree,
    volume_name: []const u8,
) !void {
    const fsck = try spawnTool(c, &.{ "fsck.hfsplus", "-fn", image }, "hfsprogs");
    if (std.mem.indexOf(u8, fsck.stdout, "Can't get device block size") != null or
        std.mem.indexOf(u8, fsck.stderr, "Can't get device block size") != null)
    {
        return fail(
            \\this fsck.hfsplus only checks block devices, and the image is a file.
            \\hfsprogs 540.1 (Debian, Ubuntu) and 332.25 (nixpkgs 24.05) check files.
        , .{});
    }
    try expectSuccess(c, fsck, &.{ "fsck.hfsplus", "-fn", image });
    try expectFsckClean(fsck, "fsck.hfsplus");

    // The technical listing gives the mode of every entry.
    const listing = try runTool(c, &.{ "7z", "l", "-slt", image }, "p7zip-full");
    var seven_zip: SevenZip = .{ .image = image, .volume_name = volume_name, .modes = .empty };
    try parseListing(c, listing.stdout, &seven_zip.modes);

    // Extract everything but the links. 7-Zip 23 refuses to create a link
    // to an absolute path, and p7zip 17 writes links out as plain files.
    // Each link's target is read with `7z e -so` during the comparison.
    const extracted = name ++ "-extracted";
    try c.out.deleteTree(c.io, extracted);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.arena, &.{ "7z", "x", "-y" });
    try argv.append(c.arena, try std.fmt.allocPrint(c.arena, "-o{s}/{s}", .{ c.out_path, extracted }));
    for (tree.nodes.items, 0..) |node, i| {
        if (node.kind != .symlink) continue;
        const path = try seven_zip.pathOf(c.arena, try tree.pathAlloc(c.arena, @fromBackingInt(@intCast(i))));
        try argv.append(c.arena, try std.fmt.allocPrint(c.arena, "-x!{s}", .{path}));
    }
    try argv.append(c.arena, image);
    _ = try runTool(c, argv.items, "p7zip-full");

    // 7-Zip puts everything in one folder named after the volume.
    var top = try c.out.openDir(c.io, extracted, .{ .iterate = true });
    defer top.close(c.io);
    var top_entries: usize = 0;
    var it = top.iterate();
    while (try it.next(c.io)) |_| top_entries += 1;
    if (top_entries != 1) return fail("{s}: 7z extracted {d} top-level entries, expected 1", .{ name, top_entries });
    var dir = top.openDir(c.io, volume_name, .{ .iterate = true }) catch |err|
        return fail("{s}: 7z did not extract a folder named '{s}': {t}", .{ name, volume_name, err });
    defer dir.close(c.io);

    try expectHolds(c, dir, tree, .{ .extracted = seven_zip });
    std.debug.print("check-hfsplus: {s}: fsck.hfsplus clean, 7z listing and extraction match\n", .{name});
}

/// Collect `Path` and `Mode` from the entries of a `7z l -slt` listing.
/// The entries follow a line of dashes, one property to a line.
fn parseListing(c: Check, listing: []const u8, modes: *std.StringHashMapUnmanaged([]const u8)) !void {
    const marker = "\n----------\n";
    const start = std.mem.indexOf(u8, listing, marker) orelse
        return fail("7z l -slt printed no entries:\n{s}", .{listing});
    var path: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, listing[start + marker.len ..], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Path = ")) {
            path = line["Path = ".len..];
        } else if (std.mem.startsWith(u8, line, "Mode = ")) {
            try modes.put(c.arena, path orelse return fail("7z l -slt gave a Mode before a Path", .{}), line["Mode = ".len..]);
        }
    }
}

/// A mode as `ls -l` and 7-Zip print it.
fn modeString(kind: Tree.Node.Kind, mode: u12) [10]u8 {
    var s: [10]u8 = "----------".*;
    s[0] = switch (kind) {
        .dir => 'd',
        .file => '-',
        .symlink => 'l',
    };
    for ("rwxrwxrwx", 0..) |letter, i| {
        if (mode & (@as(u12, 0o400) >> @intCast(i)) != 0) s[1 + i] = letter;
    }
    return s;
}

fn verifyOnMacos(c: Check, comptime name: []const u8, image: []const u8, tree: *const Tree) !void {
    // Made first, so that it is removed last, after the volume is gone.
    const mount_name = name ++ "-mount";
    try c.out.createDirPath(c.io, mount_name);
    defer c.out.deleteDir(c.io, mount_name) catch {};
    const mount_point = try std.fs.path.join(c.arena, &.{ c.out_path, mount_name });

    // Attach the raw image as a disk without mounting anything.
    const attach = try runTool(c, &.{
        "/usr/bin/hdiutil", "attach",                        "-nomount", "-readonly",
        "-imagekey",        "diskimage-class=CRawDiskImage", image,
    }, "macOS");
    // The first word of the output is the device node, such as /dev/disk4.
    var words = std.mem.tokenizeAny(u8, attach.stdout, " \t\r\n");
    const device = words.next() orelse "";
    if (!std.mem.startsWith(u8, device, "/dev/disk")) {
        return fail("hdiutil attach did not name a device: {s}", .{attach.stdout});
    }
    // Detaching also unmounts.
    defer _ = runTool(c, &.{ "/usr/bin/hdiutil", "detach", device }, "macOS") catch {};

    const raw_device = try std.fmt.allocPrint(c.arena, "/dev/r{s}", .{device["/dev/".len..]});
    const fsck = try runTool(c, &.{ "/sbin/fsck_hfs", "-fn", raw_device }, "macOS");
    try expectFsckClean(fsck, "fsck_hfs");

    _ = try runTool(c, &.{
        "/usr/sbin/diskutil", "mount", "readOnly", "-mountPoint", mount_point, device,
    }, "macOS");
    {
        var dir = try c.out.openDir(c.io, mount_name, .{ .iterate = true });
        defer dir.close(c.io);
        try expectHolds(c, dir, tree, .mounted);
    }
    std.debug.print("check-hfsplus: {s}: fsck_hfs clean, mounted volume matches\n", .{name});
}

fn expectFsckClean(result: std.process.RunResult, comptime tool: []const u8) !void {
    if (std.mem.indexOf(u8, result.stdout, "appears to be OK") == null and
        std.mem.indexOf(u8, result.stderr, "appears to be OK") == null)
    {
        return fail(tool ++ " did not report a clean volume:\n{s}{s}", .{ result.stdout, result.stderr });
    }
}

/// Run a tool that must exit with status zero. `package` says where a
/// missing tool comes from.
fn runTool(c: Check, argv: []const []const u8, package: []const u8) !std.process.RunResult {
    const result = try spawnTool(c, argv, package);
    try expectSuccess(c, result, argv);
    return result;
}

/// Run a tool and collect its output, whatever its exit status.
fn spawnTool(c: Check, argv: []const []const u8, package: []const u8) !std.process.RunResult {
    return std.process.run(c.arena, c.io, .{ .argv = argv }) catch |err| switch (err) {
        error.FileNotFound => return fail(
            "cannot find '{s}'. This check needs it and does not skip. It comes with {s}.",
            .{ argv[0], package },
        ),
        else => |e| return e,
    };
}

fn expectSuccess(c: Check, result: std.process.RunResult, argv: []const []const u8) !void {
    if (result.term.success()) return;
    const command = try std.mem.join(c.arena, " ", argv);
    return fail("'{s}' failed ({any}):\n{s}{s}", .{ command, result.term, result.stdout, result.stderr });
}

/// Check that `dir` holds exactly `tree`.
fn expectHolds(c: Check, dir: std.Io.Dir, tree: *const Tree, fidelity: Fidelity) !void {
    const nodes = tree.nodes.items;
    // The children of each entry, in tree order.
    const children = try c.arena.alloc(std.ArrayList(u32), nodes.len);
    @memset(children, .empty);
    for (nodes[1..], 1..) |node, i| try children[@backingInt(node.parent)].append(c.arena, @intCast(i));

    try expectMode(c, tree, 0, try dir.stat(c.io), fidelity);
    try expectDirHolds(c, dir, tree, children, 0, fidelity);
}

fn expectDirHolds(
    c: Check,
    dir: std.Io.Dir,
    tree: *const Tree,
    children: []const std.ArrayList(u32),
    index: u32,
    fidelity: Fidelity,
) anyerror!void {
    const io = c.io;

    var found: std.StringHashMapUnmanaged(void) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| try found.put(c.arena, try c.arena.dupe(u8, entry.name), {});

    for (children[index].items) |child| {
        const node = tree.nodes.items[child];
        const path = try tree.pathAlloc(c.arena, @fromBackingInt(@intCast(child)));

        // Links were left out of the extraction. Read the target from the
        // image instead: the data fork of a link is its target.
        if (fidelity == .extracted and node.kind == .symlink) {
            if (found.contains(node.name)) return fail("{s}: extracted, though links were excluded", .{path});
            const in_image = try fidelity.extracted.pathOf(c.arena, path);
            const data = try runTool(c, &.{ "7z", "e", "-so", fidelity.extracted.image, in_image }, "p7zip-full");
            if (!std.mem.eql(u8, node.kind.symlink, data.stdout)) {
                return fail("{s}: link data '{s}', expected '{s}'", .{ path, data.stdout, node.kind.symlink });
            }
            try expectMode(c, tree, child, null, fidelity);
            continue;
        }

        if (!found.remove(node.name)) return fail("{s}: missing", .{path});
        const stat = try dir.statFile(io, node.name, .{ .follow_symlinks = false });
        switch (node.kind) {
            .dir => {
                if (stat.kind != .directory) return fail("{s}: expected a folder, found {t}", .{ path, stat.kind });
                var sub = try dir.openDir(io, node.name, .{ .iterate = true, .follow_symlinks = false });
                defer sub.close(io);
                try expectDirHolds(c, sub, tree, children, child, fidelity);
            },
            .file => |source| {
                if (stat.kind != .file) return fail("{s}: expected a file, found {t}", .{ path, stat.kind });
                const want = switch (source) {
                    .bytes => |bytes| bytes,
                    .path => |p| try p.dir.readFileAlloc(io, p.sub_path, c.arena, .unlimited),
                };
                const got = try dir.readFileAlloc(io, node.name, c.arena, .unlimited);
                if (!std.mem.eql(u8, want, got)) {
                    return fail("{s}: contents differ ({d} bytes expected, {d} found)", .{ path, want.len, got.len });
                }
                if (fidelity == .mounted and stat.nlink != 1) {
                    return fail("{s}: link count {d}, expected 1", .{ path, stat.nlink });
                }
            },
            .symlink => |target| {
                if (stat.kind != .sym_link) return fail("{s}: expected a link, found {t}", .{ path, stat.kind });
                var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const got = buf[0..try dir.readLink(io, node.name, &buf)];
                if (!std.mem.eql(u8, target, got)) {
                    return fail("{s}: link to '{s}', expected '{s}'", .{ path, got, target });
                }
            },
        }
        try expectMode(c, tree, child, stat, fidelity);
    }

    if (found.count() != 0) {
        const here = try tree.pathAlloc(c.arena, @fromBackingInt(@intCast(index)));
        var extra = found.keyIterator();
        while (extra.next()) |name| std.debug.print("check-hfsplus: {s}/{s}: not in the tree\n", .{ here, name.* });
        return error.CheckFailed;
    }
}

/// Check the kind and permission bits of one entry: from the mounted
/// volume's own `stat`, or from 7-Zip's listing of the image.
fn expectMode(c: Check, tree: *const Tree, index: u32, stat: ?std.Io.File.Stat, fidelity: Fidelity) !void {
    const node = tree.nodes.items[index];
    const path = try tree.pathAlloc(c.arena, @fromBackingInt(@intCast(index)));
    const shown = if (index == 0) "the volume root" else path;
    switch (fidelity) {
        .mounted => {
            const got: u12 = @truncate(stat.?.permissions.toMode());
            if (got != node.attrs.mode) return fail("{s}: mode {o}, expected {o}", .{ shown, got, node.attrs.mode });
        },
        .extracted => |seven_zip| {
            const want = modeString(node.kind, node.attrs.mode);
            const got = seven_zip.modes.get(try seven_zip.pathOf(c.arena, path)) orelse
                return fail("{s}: not in the 7z listing", .{shown});
            if (!std.mem.eql(u8, &want, got)) return fail("{s}: 7z lists mode {s}, expected {s}", .{ shown, got, &want });
        },
    }
}
