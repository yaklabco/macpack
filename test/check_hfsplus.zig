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
const unicode = @import("macpack").unicode;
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
    /// The volume name as stored. See `storedName`.
    volume_name: []const u8,
    /// The `Mode` that `7z l -slt` gives for each path in the image, such
    /// as "drwxr-xr-x".
    modes: std.StringHashMapUnmanaged([]const u8),

    /// The path 7-Zip gives a tree entry: the volume name, then the stored
    /// name of each folder down to the entry.
    ///
    /// A slash stored in the entry's own name comes out differently from
    /// one 7-Zip to the next: p7zip 17 prints it as it is, 7-Zip 23 prints
    /// an underscore. The spelling that the listing has is the one returned.
    fn pathOf(z: *const SevenZip, arena: std.mem.Allocator, tree: *const Tree, index: u32) ![]const u8 {
        if (index == 0) return z.volume_name;
        var folder: []const u8 = z.volume_name;
        const parent = tree.nodes.items[index].parent;
        if (parent != .root) folder = try z.pathOf(arena, tree, @backingInt(parent));

        const name = try storedName(arena, tree.nodes.items[index].name);
        const as_stored = try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, name });
        if (z.modes.contains(as_stored) or std.mem.indexOfScalar(u8, name, '/') == null) return as_stored;
        const underscored = try arena.dupe(u8, name);
        std.mem.replaceScalar(u8, underscored, '/', '_');
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, underscored });
    }
};

/// A name as the volume stores it, written back out as UTF-8: decomposed,
/// and with any ':' turned into '/'. This is the form 7-Zip prints and
/// extracts, and the form macOS lists.
fn storedName(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.unicode.utf16LeToUtf8Alloc(arena, try unicode.hfsName(arena, name));
}

/// The key that tells whether two spellings are the same stored name: the
/// bytes of the stored UTF-16 units.
fn nameKey(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.mem.sliceAsBytes(try unicode.hfsName(arena, name));
}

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
        .volume_name = "Sample 512 \u{e9}t\u{e9}", // été, stored decomposed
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

    // The same for two spellings of one name: "Été" precomposed in upper
    // case, and "été" decomposed in lower case.
    var respelled: Tree = try .init(c.arena);
    _ = try respelled.addFile(.root, "\u{c9}t\u{e9}", .{ .bytes = "" }, .file);
    _ = try respelled.addFile(.root, "e\u{301}te\u{301}", .{ .bytes = "" }, .file);
    if (hfsplus.Volume.init(c.arena, c.io, &respelled, .{})) |_| {
        return fail("two spellings of one name were accepted in one folder", .{});
    } else |err| {
        if (err != error.DuplicateName) return fail("expected DuplicateName for two spellings, got {t}", .{err});
        std.debug.print("check-hfsplus: two spellings of one name refused, as they must be\n", .{});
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

// Non-ASCII names in the sample tree, written precomposed.
const sample_french = "Sample.app/Contents/Resources/fr.lproj";
const sample_cafe = "Caf\u{e9} cr\u{e8}me.strings"; // Café crème
const sample_hangul = "Sample.app/Contents/Resources/\u{d55c}\u{ae00}"; // 한글
const sample_hello = "\u{c548}\u{b155}.txt"; // 안녕
const sample_emoji = "\u{1f600} \u{65e5}\u{672c}\u{8a9e}.txt"; // an emoji, then 日本語
const sample_colon = "12:02 notes.txt";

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

    // Names that HFS+ stores in another form than they are written here.
    // Precomposed accents are stored decomposed.
    try dir.createDirPath(io, sample_french);
    try dir.writeFile(io, .{ .sub_path = sample_french ++ "/" ++ sample_cafe, .data = "\"Coffee\" = \"Caf\u{e9}\";\n" });
    // Hangul syllables are stored as conjoining jamos.
    try dir.createDirPath(io, sample_hangul);
    try dir.writeFile(io, .{ .sub_path = sample_hangul ++ "/" ++ sample_hello, .data = "\u{c548}\u{b155}\n" });
    // An emoji is a surrogate pair. The kanji after it stay as they are.
    try dir.writeFile(io, .{ .sub_path = sample_emoji, .data = "\u{1f600}\n" });
    // A colon is stored as a slash.
    try dir.writeFile(io, .{ .sub_path = sample_colon, .data = "A colon here is a slash in the Finder.\n" });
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
        .{ sample_french, 0o755 },
        .{ sample_french ++ "/" ++ sample_cafe, 0o644 },
        .{ sample_hangul, 0o755 },
        .{ sample_hangul ++ "/" ++ sample_hello, 0o640 },
        .{ sample_emoji, 0o644 },
        .{ sample_colon, 0o644 },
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

    // Names from several scripts in one folder, in both cases. The catalog
    // orders them by Apple's own case folding of the decomposed form, which
    // fsck checks key by key.
    const world = try tree.addDir(.root, "\u{c5}ngstr\u{f6}m", .dir); // Ångström
    const names = [_][]const u8{
        "zebra.txt",
        "\u{3a9}mega.txt", // Greek capital omega
        "\u{3b1}lpha.txt", // Greek small alpha
        "\u{416}uk.txt", // Cyrillic capital zhe
        "\u{434}a.txt", // Cyrillic small de
        "\u{e9}clair.txt", // é
        "Eclair.txt",
        "\u{c9}t\u{e9}.txt", // Été
        "stra\u{df}e.txt", // ß
        "\u{1ea5}.txt", // a with circumflex and acute: two marks
        "\u{d55c}\u{ae00}.txt", // Hangul
        "\u{65e5}\u{672c}\u{8a9e}.txt", // kanji
        "\u{1f600}.txt", // outside the Basic Multilingual Plane
        "\u{2126}.txt", // ohm sign, which HFS+ leaves composed
        "na\u{ef}ve:colon.txt", // ï, and a colon stored as a slash
    };
    for (names, 0..) |name, i| {
        _ = try tree.addFile(world, name, .{ .bytes = try noise(arena, 100 + i, 900 + i) }, .file);
    }
    return tree;
}

/// ASCII characters for random names. Left out: '/' and NUL, which no name
/// can hold, ':', which HFS+ stores as '/', and the characters that 7-Zip
/// or a shell-minded tool might treat as a wildcard, a quote or a separator.
const name_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 !#$%&'()+,-.;=@[]^_`{}~";

/// Other characters for random names, chosen to exercise every rule of
/// HFS+ name storage and ordering.
const name_code_points = latin ++ marks ++ greek_and_cyrillic ++ hangul ++ others;

/// Latin letters with accents, in both cases, stored decomposed. The last
/// two carry two marks each.
const latin = [_]u21{ 0xe9, 0xc9, 0xe8, 0xfc, 0xdc, 0xf1, 0xd1, 0xe7, 0xdf, 0xf8, 0xd8, 0xe5, 0xc5, 0x1ea5, 0x01d5 };
/// Combining marks on their own, of different combining classes, so that
/// some sequences need reordering.
const marks = [_]u21{ 0x301, 0x308, 0x323, 0x327 };
const greek_and_cyrillic = [_]u21{ 0x3b1, 0x391, 0x3c9, 0x3a9, 0x3ac, 0x436, 0x416, 0x44f, 0x42f, 0x451, 0x419 };
/// Syllables, which become two or three jamos each.
const hangul = [_]u21{ 0xd55c, 0xae00, 0xac00 };
const others = [_]u21{
    0x65e5, 0x672c, // kanji
    0x2126, 0x212b, 0xf900, // left composed: U+2000..U+2FFF and U+F900..U+FAFF
    0xfb01, // a ligature with no canonical decomposition
    0x200c, // zero width non-joiner, which the name order ignores
    0x1f600, // outside the Basic Multilingual Plane
};

/// 3000 files with random names and sizes in 60 folders, some of them
/// nested, from a fixed seed. One file in five has an ASCII name of 200 to
/// 255 characters. The rest have up to 40 characters, a fifth of them not
/// ASCII.
fn randomTree(arena: std.mem.Allocator) !Tree {
    var tree: Tree = try .init(arena);
    var prng: std.Random.DefaultPrng = .init(0x6d61_6370_6163_6b00);
    const random = prng.random();

    var folders: std.ArrayList(Tree.Id) = .empty;
    try folders.append(arena, .root);
    // The stored names already in each folder, so that no two entries of a
    // folder are the same name to HFS+.
    var taken: std.ArrayList(std.ArrayList([]const u16)) = .empty;
    try taken.append(arena, .empty);

    var made: usize = 0;
    while (made < 3060) {
        const folder = random.uintLessThan(usize, folders.items.len);
        const long = random.uintLessThan(u8, 5) == 0;
        const len = if (long) random.intRangeAtMost(usize, 200, 255) else random.intRangeAtMost(usize, 1, 40);

        var name: std.ArrayList(u8) = .empty;
        for (0..len) |_| {
            if (long or random.uintLessThan(u8, 5) != 0) {
                try name.append(arena, name_alphabet[random.uintLessThan(usize, name_alphabet.len)]);
            } else {
                var utf8: [4]u8 = undefined;
                const code_point = name_code_points[random.uintLessThan(usize, name_code_points.len)];
                try name.appendSlice(arena, utf8[0..try std.unicode.utf8Encode(code_point, &utf8)]);
            }
        }
        // 7-Zip tidies names that start or end with a space or a dot when
        // it extracts them, so such names cannot be compared.
        if (std.mem.indexOfScalar(u8, " .", name.items[0]) != null) continue;
        if (std.mem.indexOfScalar(u8, " .", name.items[name.items.len - 1]) != null) continue;

        // The stored form must fit an HFS+ name, and must fit the 255 bytes
        // that a Linux file system gives the extracted name.
        const units = unicode.hfsName(arena, name.items) catch |err| switch (err) {
            error.NameTooLong => continue,
            else => |e| return e,
        };
        if ((try std.unicode.utf16LeToUtf8Alloc(arena, units)).len > 255) continue;
        // A name made only of ignored characters is the empty name, which
        // belongs to the folder's thread record.
        if (unicode.compareNames(units, &.{}) == .eq) continue;
        const clashes = for (taken.items[folder].items) |other| {
            if (unicode.compareNames(units, other) == .eq) break true;
        } else false;
        if (clashes) continue;
        try taken.items[folder].append(arena, units);

        if (made % 51 == 0) {
            try folders.append(arena, try tree.addDir(folders.items[folder], name.items, .dir));
            try taken.append(arena, .empty);
        } else {
            const bytes = try noise(arena, random.uintLessThan(usize, 300), made);
            _ = try tree.addFile(folders.items[folder], name.items, .{ .bytes = bytes }, if (made % 2 == 0) .file else .executable);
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
    var seven_zip: SevenZip = .{ .image = image, .volume_name = try storedName(c.arena, volume_name), .modes = .empty };
    try parseListing(c, listing.stdout, &seven_zip.modes);

    // Extract everything but the links and the names with a colon. 7-Zip 23
    // refuses to create a link to an absolute path, and p7zip 17 writes
    // links out as plain files. A colon is stored as a slash, which p7zip 17
    // takes for a folder and 7-Zip 23 renames. Each of these is read with
    // `7z e -so` during the comparison.
    const extracted = name ++ "-extracted";
    try c.out.deleteTree(c.io, extracted);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.arena, &.{ "7z", "x", "-y" });
    try argv.append(c.arena, try std.fmt.allocPrint(c.arena, "-o{s}/{s}", .{ c.out_path, extracted }));
    for (tree.nodes.items, 0..) |node, i| {
        if (!readFromImage(node)) continue;
        const path = try seven_zip.pathOf(c.arena, tree, @intCast(i));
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
    var dir = top.openDir(c.io, seven_zip.volume_name, .{ .iterate = true }) catch |err|
        return fail("{s}: 7z did not extract a folder named '{s}': {t}", .{ name, seven_zip.volume_name, err });
    defer dir.close(c.io);

    try expectHolds(c, dir, tree, .{ .extracted = seven_zip });
    std.debug.print("check-hfsplus: {s}: fsck.hfsplus clean, 7z listing and extraction match\n", .{name});
}

/// Whether 7-Zip cannot extract an entry as it is on the volume, so that
/// the check reads its data fork from the image instead.
fn readFromImage(node: Tree.Node) bool {
    return node.kind == .symlink or std.mem.indexOfScalar(u8, node.name, ':') != null;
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

    // What is in the folder, keyed by stored name. The names read back are
    // decomposed, so they can differ byte for byte from the names that went
    // in and still be the same names.
    var found: std.StringHashMapUnmanaged([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const listed = try c.arena.dupe(u8, entry.name);
        try found.put(c.arena, try nameKey(c.arena, listed), listed);
    }

    for (children[index].items) |child| {
        const node = tree.nodes.items[child];
        const path = try tree.pathAlloc(c.arena, @fromBackingInt(@intCast(child)));

        // Links and names with a colon were left out of the extraction.
        // Read the data fork from the image instead. For a link, that is
        // its target.
        if (fidelity == .extracted and readFromImage(node)) {
            if (found.contains(try nameKey(c.arena, node.name))) {
                return fail("{s}: extracted, though it was excluded", .{path});
            }
            const want = switch (node.kind) {
                .dir => return fail("{s}: this check cannot read a folder with a colon back through 7z", .{path}),
                .symlink => |target| target,
                .file => |source| switch (source) {
                    .bytes => |bytes| bytes,
                    .path => |p| try p.dir.readFileAlloc(io, p.sub_path, c.arena, .unlimited),
                },
            };
            const in_image = try fidelity.extracted.pathOf(c.arena, tree, child);
            const data = try runTool(c, &.{ "7z", "e", "-so", fidelity.extracted.image, in_image }, "p7zip-full");
            if (!std.mem.eql(u8, want, data.stdout)) {
                return fail("{s}: 7z read {d} bytes from the image that are not the {d} expected", .{ path, data.stdout.len, want.len });
            }
            try expectMode(c, tree, child, null, fidelity);
            continue;
        }

        // From here on, use the name as the folder lists it.
        const listed = (found.fetchRemove(try nameKey(c.arena, node.name)) orelse
            return fail("{s}: missing", .{path})).value;
        const stat = try dir.statFile(io, listed, .{ .follow_symlinks = false });
        switch (node.kind) {
            .dir => {
                if (stat.kind != .directory) return fail("{s}: expected a folder, found {t}", .{ path, stat.kind });
                var sub = try dir.openDir(io, listed, .{ .iterate = true, .follow_symlinks = false });
                defer sub.close(io);
                try expectDirHolds(c, sub, tree, children, child, fidelity);
            },
            .file => |source| {
                if (stat.kind != .file) return fail("{s}: expected a file, found {t}", .{ path, stat.kind });
                const want = switch (source) {
                    .bytes => |bytes| bytes,
                    .path => |p| try p.dir.readFileAlloc(io, p.sub_path, c.arena, .unlimited),
                };
                const got = try dir.readFileAlloc(io, listed, c.arena, .unlimited);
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
                const got = buf[0..try dir.readLink(io, listed, &buf)];
                if (!std.mem.eql(u8, target, got)) {
                    return fail("{s}: link to '{s}', expected '{s}'", .{ path, got, target });
                }
            },
        }
        try expectMode(c, tree, child, stat, fidelity);
    }

    if (found.count() != 0) {
        const here = try tree.pathAlloc(c.arena, @fromBackingInt(@intCast(index)));
        var extra = found.valueIterator();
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
            const got = seven_zip.modes.get(try seven_zip.pathOf(c.arena, tree, index)) orelse
                return fail("{s}: not in the 7z listing", .{shown});
            if (!std.mem.eql(u8, &want, got)) return fail("{s}: 7z lists mode {s}, expected {s}", .{ shown, got, &want });
        },
    }
}
