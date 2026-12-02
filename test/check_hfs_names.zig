// SPDX-License-Identifier: Apache-2.0

//! Checks `macpack.unicode` against the HFS Plus implementation in macOS.
//!
//! `zig build check-hfs-names` runs this on macOS. It creates a scratch HFS
//! Plus disk image with hdiutil, mounts it, and makes files on it through
//! the ordinary file API, so that macOS itself decides how each name is
//! stored and where it sorts. Then it checks four things:
//!
//! - Stored form: macOS stores each name as `hfsName` converts it. Reading a
//!   folder returns the stored names.
//! - Catalog order: reading a folder returns names in catalog order, and
//!   that order is the one `compareNames` gives.
//! - Equality: macOS takes two names for the same file exactly when
//!   `compareNames` calls them equal.
//! - On disk: after unmounting, the image holds the very code units that
//!   `hfsName` gives. This covers what reading a folder cannot show, since
//!   macOS converts names again on the way out.
//!
//! The names cover every code point of the Basic Multilingual Plane, apart
//! from thinned-out runs of ideographs and private use characters, and a
//! sample of the other planes. Each of those code points is also paired with
//! combining marks, which shows the combining class macOS gives it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const unicode = @import("macpack").unicode;

const usage =
    \\usage: check-hfs-names <scratch-dir>
    \\       check-hfs-names --in <dir-on-an-hfs-plus-volume>
    \\
    \\The first form creates and mounts an HFS Plus disk image under
    \\<scratch-dir>, which needs hdiutil. The second uses a folder on a volume
    \\that is already mounted, and skips the on-disk check.
    \\
;

/// How many problems of one kind to print in full.
const max_reported = 40;

/// The most a scratch image may grow to.
const max_image_size = 1 << 30;

const Report = struct {
    w: *Io.Writer,
    failures: usize = 0,

    fn fail(r: *Report, comptime fmt: []const u8, args: anytype) Io.Writer.Error!void {
        r.failures += 1;
        if (r.failures <= max_reported) try r.w.print("  " ++ fmt ++ "\n", args);
        if (r.failures == max_reported + 1) try r.w.writeAll("  ...\n");
    }

    /// Prints the outcome of one check. Returns whether it passed.
    fn finish(r: *Report, checked: usize) Io.Writer.Error!bool {
        if (r.failures == 0) {
            try r.w.print("  ok, {d} names\n", .{checked});
        } else {
            try r.w.print("  {d} problems in {d} names\n", .{ r.failures, checked });
        }
        try r.w.flush();
        return r.failures == 0;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    var stderr_buf: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writer(io, &stderr_buf);
    const w = &stderr.interface;
    defer w.flush() catch {};

    const cwd = Io.Dir.cwd();
    if (args.len == 3 and std.mem.eql(u8, args[1], "--in")) {
        var root = try cwd.openDir(io, args[2], .{});
        defer root.close(io);
        return @intFromBool(!try checkMounted(io, arena, w, root));
    }
    if (args.len != 2) {
        try w.writeAll(usage);
        return 2;
    }

    const scratch = args[1];
    const image = try std.fs.path.join(arena, &.{ scratch, "names.sparseimage" });
    const mount_point = try std.fs.path.join(arena, &.{ scratch, "mnt" });
    try cwd.createDirPath(io, mount_point);

    // A sparse image takes only the space the catalog grows to.
    try run(io, arena, w, &.{ "hdiutil", "create", "-ov", "-type", "SPARSE", "-size", "1g", "-fs", "HFS+", "-volname", "macpack-names", image });

    var passed = true;
    {
        try run(io, arena, w, &.{ "hdiutil", "attach", image, "-nobrowse", "-mountpoint", mount_point });
        defer run(io, arena, w, &.{ "hdiutil", "detach", mount_point, "-force" }) catch {};

        var root = try cwd.openDir(io, mount_point, .{});
        defer root.close(io);
        passed = try checkMounted(io, arena, w, root);
        try createProbes(io, root);
    }
    // Unmounting has written the catalog out.
    const image_bytes = try cwd.readFileAlloc(io, image, arena, .limited(max_image_size));
    try w.writeAll("on disk:\n");
    var report: Report = .{ .w = w };
    const checked = try checkOnDisk(&report, image_bytes);
    if (!try report.finish(checked)) passed = false;

    return @intFromBool(!passed);
}

fn run(io: Io, arena: Allocator, w: *Io.Writer, argv: []const []const u8) !void {
    const result = try std.process.run(arena, io, .{ .argv = argv });
    if (result.term.success()) return;
    try w.print("{s} {s} failed:\n{s}{s}", .{ argv[0], argv[1], result.stdout, result.stderr });
    return error.CommandFailed;
}

/// Runs the checks that need a mounted volume. Returns whether all passed.
fn checkMounted(io: Io, arena: Allocator, w: *Io.Writer, root: Io.Dir) !bool {
    var passed = true;
    inline for (.{
        .{ "stored form", "stored", checkStoredForm },
        .{ "catalog order", "order", checkCatalogOrder },
        .{ "equality", "equal", checkEquality },
    }) |check| {
        const title, const sub_path, const function = check;
        try root.createDir(io, sub_path, .default_dir);
        var dir = try root.openDir(io, sub_path, .{ .iterate = true });
        defer dir.close(io);

        try w.print("{s}:\n", .{title});
        var report: Report = .{ .w = w };
        const checked: usize = try function(io, arena, dir, &report);
        if (!try report.finish(checked)) passed = false;
    }
    return passed;
}

/// Whether the sweeps make names for this code point. Left out are NUL and
/// '/', which no path component can hold, the surrogates, and all but one in
/// 64 of the characters in long runs that behave alike.
fn isSwept(cp: u21, thin_hangul: bool) bool {
    return switch (cp) {
        0, '/' => false,
        0xD800...0xDFFF => false,
        0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF, 0xE000...0xF8FF => cp % 64 == 0,
        0xAC00...0xD7A3 => !thin_hangul or cp % 64 == 0 or cp == 0xD7A3,
        0x10000...0x10FFFF => switch (cp) {
            // Musical symbols, some of which Unicode 3.2 decomposes and some
            // of which are combining marks, and the supplementary CJK
            // compatibility ideographs.
            0x1D100...0x1D1FF, 0x2F800...0x2FA1F => true,
            0x1109A, 0x1109C, 0x110AB, 0x1F600 => true,
            // Noncharacters at the end of a plane.
            0x1FFFE, 0x1FFFF, 0x10FFFE, 0x10FFFF => true,
            else => cp % 0x400 == 0,
        },
        else => true,
    };
}

const Name = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn slice(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }

    fn add(n: *Name, comptime fmt: []const u8, args: anytype) void {
        n.len += (std.fmt.bufPrint(n.buf[n.len..], fmt, args) catch unreachable).len;
    }

    fn addChar(n: *Name, cp: u21) void {
        n.len += std.unicode.utf8Encode(cp, n.buf[n.len..]) catch unreachable;
    }
};

/// Names whose stored form is checked. Each begins with a label that says
/// how to rebuild the name, and that keeps names apart whatever macOS does
/// to the characters after it.
const Case = struct {
    kind: Kind,
    a: u21 = 0,
    b: u21 = 0,

    const Kind = enum(u8) {
        /// The character `a`.
        single = 'S',
        /// The letter "a", then the characters `a` and `b`. If macOS gives
        /// `a` a higher combining class than `b`, it stores them swapped.
        pair = 'P',
        /// Entry `a` of `sequences`.
        sequence = 'Q',
    };

    const label_len = 14;

    fn name(c: Case) Name {
        var n: Name = .{};
        n.add("{c}{X:0>6}{X:0>6}=", .{ @backingInt(c.kind), c.a, c.b });
        switch (c.kind) {
            .single => n.addChar(c.a),
            .pair => {
                n.addChar('a');
                n.addChar(c.a);
                n.addChar(c.b);
            },
            .sequence => n.add("{s}", .{sequences[c.a]}),
        }
        return n;
    }

    /// Reads the label back from a name that came out of a folder.
    fn parse(stored: []const u8) ?Case {
        if (stored.len < label_len or stored[label_len - 1] != '=') return null;
        const kind = std.enums.fromInt(Kind, stored[0]) orelse return null;
        const a = std.fmt.parseInt(u21, stored[1..7], 16) catch return null;
        const b = std.fmt.parseInt(u21, stored[7..13], 16) catch return null;
        return .{ .kind = kind, .a = a, .b = b };
    }
};

/// Longer names: marks to reorder across characters, marks that must stay
/// behind a base character, and decompositions next to marks.
const sequences = [_][]const u8{
    "a\u{0301}\u{0323}",
    "\u{00E9}\u{0323}",
    "a\u{0345}\u{0301}\u{0323}\u{0327}",
    "a\u{0301}\u{0300}\u{0323}",
    "\u{0301}a\u{0323}",
    "a\u{0301}b\u{0323}",
    "\u{1EA1}\u{0301}",
    "\u{01D5}\u{0323}",
    "\u{1F82}\u{0301}",
    "\u{2126}\u{0301}",
    "\u{FB2C}\u{05B0}",
    "\u{D55C}\u{AE00}",
    "\u{1100}\u{1161}\u{11A8}",
    "\u{AC00}\u{11A8}",
    "12:00 noon",
    "\u{1D15E}\u{1D16E}",
};

/// A combining mark of class 1, the lowest, and one of class 240, the
/// highest in Unicode 3.2. Pairing a character with these two shows whether
/// macOS gives it a combining class at all.
const lowest_mark = 0x0334;
const highest_mark = 0x0345;

fn checkStoredForm(io: Io, arena: Allocator, dir: Io.Dir, report: *Report) !usize {
    var cases: std.ArrayList(Case) = .empty;

    // One mark stands for each combining class.
    var class_marks: [256]u21 = @splat(0);
    var marks: std.ArrayList(u21) = .empty;
    for (1..0x110000) |i| {
        const cp: u21 = @intCast(i);
        const class = unicode.combiningClass(cp);
        if (class == 0) continue;
        try marks.append(arena, cp);
        if (class_marks[class] == 0) class_marks[class] = cp;
    }

    for (1..0x110000) |i| {
        const cp: u21 = @intCast(i);
        if (!isSwept(cp, false)) continue;
        try cases.append(arena, .{ .kind = .single, .a = cp });
        try cases.append(arena, .{ .kind = .pair, .a = cp, .b = lowest_mark });
        try cases.append(arena, .{ .kind = .pair, .a = highest_mark, .b = cp });
    }
    // The marks that stand for two classes, in both orders, show that macOS
    // ranks the classes as Unicode 3.2 does.
    for (class_marks) |first| {
        for (class_marks) |second| {
            if (first != 0 and second != 0 and first != second) {
                try cases.append(arena, .{ .kind = .pair, .a = first, .b = second });
            }
        }
    }
    // A mark and the one that stands for its class keep their order both
    // ways, which shows that macOS gives the two the same class.
    for (marks.items) |mark| {
        const same_class = class_marks[unicode.combiningClass(mark)];
        if (mark == same_class) continue;
        try cases.append(arena, .{ .kind = .pair, .a = mark, .b = same_class });
        try cases.append(arena, .{ .kind = .pair, .a = same_class, .b = mark });
    }
    for (0..sequences.len) |i| try cases.append(arena, .{ .kind = .sequence, .a = @intCast(i) });

    var created: usize = 0;
    for (cases.items) |case| {
        createEmpty(io, dir, case.name().slice(), true) catch |err| switch (err) {
            // The same pair can come from two of the loops above.
            error.PathAlreadyExists => continue,
            else => {
                try report.fail("{x}: cannot create a file: {t}", .{ case.name().slice(), err });
                continue;
            },
        };
        created += 1;
    }

    var seen: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const case = Case.parse(entry.name) orelse continue;
        seen += 1;

        const name = case.name();
        const from_macos = entry.name[Case.label_len..];
        const given = name.slice()[Case.label_len..];
        var units: [unicode.max_name_units]u16 = undefined;
        if (unicode.hfsNameBuf(&units, name.slice())) |stored| {
            const expected = try posixName(arena, stored);
            if (!std.mem.eql(u8, expected, entry.name)) {
                try report.fail("{x}: the volume stores {x}, hfsName gives {x}", .{ given, from_macos, expected[Case.label_len..] });
            }
        } else |err| {
            // hfsName refuses a name only if macOS would not store it as given.
            if (std.mem.eql(u8, name.slice(), entry.name)) {
                try report.fail("{x}: the volume stores it unchanged, hfsName fails with {t}", .{ given, err });
            }
        }
    }
    if (seen != created) try report.fail("created {d} files, found {d}", .{ created, seen });
    return created;
}

/// The name the catalog order check gives `cp`: the character first, so
/// that it decides the order, then its number to keep names apart.
fn catalogOrderName(cp: u21) Name {
    var name: Name = .{};
    name.addChar(cp);
    name.add("-{X:0>6}", .{cp});
    return name;
}

fn checkCatalogOrder(io: Io, arena: Allocator, dir: Io.Dir, report: *Report) !usize {
    _ = arena;
    var units: [unicode.max_name_units]u16 = undefined;
    var prev_units: [unicode.max_name_units]u16 = undefined;

    var created: usize = 0;
    for (1..0x110000) |i| {
        const cp: u21 = @intCast(i);
        if (!isSwept(cp, true)) continue;
        const name = catalogOrderName(cp);
        // The stored form check covers the names hfsName refuses.
        _ = unicode.hfsNameBuf(&units, name.slice()) catch continue;
        createEmpty(io, dir, name.slice(), true) catch |err| {
            try report.fail("U+{X:0>4}: cannot create a file: {t}", .{ cp, err });
            continue;
        };
        created += 1;
    }

    var seen: usize = 0;
    var prev_cp: ?u21 = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const separator = std.mem.findScalarLast(u8, entry.name, '-') orelse continue;
        const cp = std.fmt.parseInt(u21, entry.name[separator + 1 ..], 16) catch continue;
        seen += 1;

        if (prev_cp) |prev| {
            const order = unicode.compareNames(
                try unicode.hfsNameBuf(&prev_units, catalogOrderName(prev).slice()),
                try unicode.hfsNameBuf(&units, catalogOrderName(cp).slice()),
            );
            if (order != .lt) {
                try report.fail("the volume sorts U+{X:0>4} before U+{X:0>4}, compareNames says {t}", .{ prev, cp, order });
            }
        }
        prev_cp = cp;
    }
    if (seen != created) try report.fail("created {d} files, found {d}", .{ created, seen });
    return created;
}

/// Names that look alike and must stay different.
const different_pairs = [_][2][]const u8{
    .{ "\u{0130}", "i" }, // dotted capital I
    .{ "\u{0131}", "I" }, // dotless small i
    .{ "\u{00DF}", "ss" }, // sharp s
    .{ "\u{00AD}", "" }, // soft hyphen
    .{ "\u{200B}", "" }, // zero width space
    .{ "\u{2010}", "-" }, // hyphen
    .{ "\u{212B}", "\u{00C5}" }, // angstrom sign stays composed
    .{ "\u{03C3}", "\u{03C2}" }, // final sigma
    .{ "\u{1D15E}", "\u{1D157}\u{1D165}" }, // musical symbol stays composed
};

/// Names that differ in composition, or in case under an accent, and must
/// be the same.
const same_pairs = [_][2][]const u8{
    .{ "\u{00E9}", "e\u{0301}" },
    .{ "\u{00C9}", "\u{00E9}" },
    .{ "\u{AC01}", "\u{1100}\u{1161}\u{11A8}" },
    .{ "a\u{0301}\u{0323}", "\u{1EA1}\u{0301}" },
    .{ "\u{0340}", "\u{0300}" },
    .{ "a\u{200C}b", "ab" },
};

fn checkEquality(io: Io, arena: Allocator, dir: Io.Dir, report: *Report) !usize {
    _ = arena;
    var pairs: usize = 0;

    // Every code unit the case folding changes, against what it folds to.
    // An ignored unit is paired with no character at all.
    for (1..0x10000) |i| {
        const unit: u16 = @intCast(i);
        const folded = unicode.foldUnit(unit);
        if (folded == unit or unit == '/' or (unit >= 0xD800 and unit <= 0xDFFF)) continue;

        var a: Name = .{};
        var b: Name = .{};
        a.add("{X:0>4}=", .{unit});
        b.add("{X:0>4}=", .{unit});
        a.addChar(unit);
        if (folded != 0) b.addChar(folded);
        try checkPair(io, dir, report, a.slice(), b.slice());
        pairs += 1;
    }

    // Each pair gets a prefix of its own, so that it meets no other pair.
    for (different_pairs ++ same_pairs, 0..) |pair, i| {
        var a: Name = .{};
        var b: Name = .{};
        a.add("pair{d}={s}", .{ i, pair[0] });
        b.add("pair{d}={s}", .{ i, pair[1] });
        try checkPair(io, dir, report, a.slice(), b.slice());
        pairs += 1;
    }
    return pairs;
}

/// Creates `a`, then tries to create `b`. macOS refuses the second exactly
/// when it takes the two names for the same file.
fn checkPair(io: Io, dir: Io.Dir, report: *Report, a: []const u8, b: []const u8) !void {
    var a_units: [unicode.max_name_units]u16 = undefined;
    var b_units: [unicode.max_name_units]u16 = undefined;
    const equal = unicode.compareNames(try unicode.hfsNameBuf(&a_units, a), try unicode.hfsNameBuf(&b_units, b)) == .eq;

    createEmpty(io, dir, a, true) catch |err| {
        return report.fail("{x}: cannot create a file: {t}", .{ a, err });
    };
    const exists = if (createEmpty(io, dir, b, true)) false else |err| switch (err) {
        error.PathAlreadyExists => true,
        else => return report.fail("{x}: cannot create a file: {t}", .{ b, err }),
    };
    if (exists != equal) {
        try report.fail("{x} and {x}: the volume says {s}, compareNames says {s}", .{
            a,                                   b,
            if (exists) "same" else "different", if (equal) "same" else "different",
        });
    }
}

fn createEmpty(io: Io, dir: Io.Dir, name: []const u8, exclusive: bool) !void {
    const file = try dir.createFile(io, name, .{ .exclusive = exclusive });
    file.close(io);
}

/// The name a POSIX program sees for a stored name: UTF-8, with the ':' and
/// '/' swap undone, and with NUL shown as U+2400.
fn posixName(arena: Allocator, stored: []const u16) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < stored.len) : (i += 1) {
        var cp: u21 = stored[i];
        if (cp >= 0xD800 and cp <= 0xDBFF and i + 1 < stored.len) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (stored[i + 1] - 0xDC00);
            i += 1;
        }
        cp = switch (cp) {
            '/' => ':',
            ':' => '/',
            0 => 0x2400,
            else => cp,
        };
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(arena, buf[0..len]);
    }
    return out.items;
}

/// Names looked for in the raw image. Each is an ASCII stem that macOS
/// stores as it is, then the characters under test.
const Probe = struct { stem: []const u8, tail: []const u8 };

const probes = [_]Probe{
    .{ .stem = "macpack-probe-colon-", .tail = "a:b" },
    .{ .stem = "macpack-probe-nul-", .tail = "a\u{2400}b" },
    .{ .stem = "macpack-probe-acute-", .tail = "\u{00E9}" },
    .{ .stem = "macpack-probe-marks-", .tail = "a\u{0301}\u{0323}" },
    .{ .stem = "macpack-probe-hangul-", .tail = "\u{AC01}" },
    .{ .stem = "macpack-probe-angstrom-", .tail = "\u{212B}" },
    .{ .stem = "macpack-probe-ideograph-", .tail = "\u{2F800}" },
    .{ .stem = "macpack-probe-note-", .tail = "\u{1D15E}" },
};

fn createProbes(io: Io, root: Io.Dir) !void {
    try root.createDir(io, "disk", .default_dir);
    var dir = try root.openDir(io, "disk", .{});
    defer dir.close(io);
    for (probes) |probe| {
        var name: Name = .{};
        name.add("{s}{s}", .{ probe.stem, probe.tail });
        try createEmpty(io, dir, name.slice(), true);
    }
}

/// Looks in the raw image for the catalog key name of each probe: a 16-bit
/// length, then the code units, all big-endian.
fn checkOnDisk(report: *Report, image: []const u8) !usize {
    for (probes) |probe| {
        var name: Name = .{};
        name.add("{s}{s}", .{ probe.stem, probe.tail });
        var units: [unicode.max_name_units]u16 = undefined;
        const stored = try unicode.hfsNameBuf(&units, name.slice());

        var key: [2 + 2 * unicode.max_name_units]u8 = undefined;
        std.mem.writeInt(u16, key[0..2], @intCast(stored.len), .big);
        for (stored, 0..) |unit, i| std.mem.writeInt(u16, key[2 + 2 * i ..][0..2], unit, .big);
        const key_len = 2 + 2 * stored.len;
        if (std.mem.find(u8, image, key[0..key_len]) != null) continue;

        // Show what follows the stem in the image instead.
        const stem = key[2..][0 .. 2 * probe.stem.len];
        if (std.mem.find(u8, image, stem)) |at| {
            const tail_start = at + stem.len;
            const tail = image[tail_start..@min(image.len, tail_start + 2 * (stored.len - probe.stem.len) + 4)];
            try report.fail("{s}: the image holds {x} after the stem, hfsName gives {x}", .{ probe.stem, tail, key[2 + stem.len .. key_len] });
        } else {
            try report.fail("{s}: the image does not hold this name", .{probe.stem});
        }
    }
    return probes.len;
}
