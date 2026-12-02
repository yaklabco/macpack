// SPDX-License-Identifier: Apache-2.0

//! Checks `macpack.unicode` against the HFS Plus implementation in macOS.
//!
//! `zig build check-hfs-names` runs this on macOS. It creates a scratch HFS
//! Plus disk image with hdiutil, mounts it, and makes files on it through
//! the ordinary file API, so that macOS itself decides how each name is
//! stored and where it sorts. Then it checks three things:
//!
//! - Stored form: macOS stores each name as `hfsName` converts it. Reading a
//!   folder returns the stored names.
//! - Catalog order: reading a folder returns names in catalog order, and
//!   that order is the one `compareNames` gives.
//! - Equality: macOS takes two names for the same file exactly when
//!   `compareNames` calls them equal.
//!
//! The names cover every code point of the Basic Multilingual Plane, apart
//! from thinned-out runs of ideographs and private use characters, and a
//! sample of the other planes.

const std = @import("std");
const Io = std.Io;
const unicode = @import("macpack").unicode;

const usage =
    \\usage: check-hfs-names <scratch-dir>
    \\       check-hfs-names --in <dir-on-an-hfs-plus-volume>
    \\
    \\The first form creates and mounts an HFS Plus disk image under
    \\<scratch-dir>, which needs hdiutil. The second uses a folder on a volume
    \\that is already mounted.
    \\
;

/// How many problems of one kind to print in full.
const max_reported = 40;

const Report = struct {
    w: *Io.Writer,
    failures: usize = 0,

    fn fail(r: *Report, comptime fmt: []const u8, args: anytype) void {
        r.failures += 1;
        if (r.failures <= max_reported) r.w.print("  " ++ fmt ++ "\n", args) catch {};
        if (r.failures == max_reported + 1) r.w.writeAll("  ...\n") catch {};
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
        return runChecks(io, arena, w, root);
    }
    if (args.len != 2) {
        try w.writeAll(usage);
        return 2;
    }

    const scratch = args[1];
    try cwd.createDirPath(io, scratch);
    const image = try std.fs.path.join(arena, &.{ scratch, "names.sparseimage" });
    const mount_point = try std.fs.path.join(arena, &.{ scratch, "mnt" });
    try cwd.createDirPath(io, mount_point);

    // A sparse image takes only the space the catalog grows to.
    try run(io, arena, w, &.{ "hdiutil", "create", "-ov", "-type", "SPARSE", "-size", "1g", "-fs", "HFS+", "-volname", "macpack-names", image });
    try run(io, arena, w, &.{ "hdiutil", "attach", image, "-nobrowse", "-mountpoint", mount_point });
    defer run(io, arena, w, &.{ "hdiutil", "detach", mount_point, "-force" }) catch {};

    var root = try cwd.openDir(io, mount_point, .{});
    defer root.close(io);
    return runChecks(io, arena, w, root);
}

fn run(io: Io, arena: std.mem.Allocator, w: *Io.Writer, argv: []const []const u8) !void {
    const result = try std.process.run(arena, io, .{ .argv = argv });
    if (result.term.success()) return;
    try w.print("{s} {s} failed:\n{s}{s}", .{ argv[0], argv[1], result.stdout, result.stderr });
    return error.CommandFailed;
}

fn runChecks(io: Io, arena: std.mem.Allocator, w: *Io.Writer, root: Io.Dir) !u8 {
    var failed = false;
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
        if (report.failures == 0) {
            try w.print("  ok, {d} names\n", .{checked});
        } else {
            try w.print("  {d} of {d} names differ from the volume\n", .{ report.failures, checked });
            failed = true;
        }
        try w.flush();
    }
    return @intFromBool(failed);
}

/// Whether the sweeps make a name for this code point. Left out are NUL and
/// '/', which no file name can hold, the surrogates, and all but one in 64
/// of the characters in long runs that behave alike.
fn isSwept(cp: u21, thin_hangul: bool) bool {
    return switch (cp) {
        0, '/' => false,
        0xD800...0xDFFF => false,
        0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF, 0xE000...0xF8FF => cp % 64 == 0,
        0xAC00...0xD7A3 => !thin_hangul or cp % 64 == 0 or cp == 0xD7A3,
        0x10000...0x10FFFF => switch (cp) {
            // Musical symbols, some of which Unicode 3.2 decomposes, and the
            // supplementary CJK compatibility ideographs, which stay composed.
            0x1D100...0x1D1FF, 0x2F800...0x2FA1F => true,
            0x1109A, 0x1109C, 0x110AB, 0x1F600, 0x10FFFF => true,
            else => cp % 0x400 == 0,
        },
        else => true,
    };
}

const Name = struct {
    buf: [32]u8 = undefined,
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

/// The name the stored form check gives `cp`: its number, then the
/// character. The number keeps the names apart whatever macOS does to the
/// character.
fn storedFormName(cp: u21) Name {
    var name: Name = .{};
    name.add("{X:0>6}=", .{cp});
    name.addChar(cp);
    return name;
}

fn checkStoredForm(io: Io, arena: std.mem.Allocator, dir: Io.Dir, report: *Report) !usize {
    var created: usize = 0;
    for (1..0x110000) |i| {
        const cp: u21 = @intCast(i);
        if (!isSwept(cp, false)) continue;
        const name = storedFormName(cp);
        createEmpty(io, dir, name.slice(), false) catch |err| {
            report.fail("U+{X:0>4}: cannot create a file: {t}", .{ cp, err });
            continue;
        };
        created += 1;
    }

    var seen: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const separator = std.mem.findScalar(u8, entry.name, '=') orelse continue;
        const cp = std.fmt.parseInt(u21, entry.name[0..separator], 16) catch continue;
        seen += 1;

        var units: [unicode.max_name_units]u16 = undefined;
        const expected = posixName(arena, try unicode.hfsNameBuf(&units, storedFormName(cp).slice()));
        if (!std.mem.eql(u8, expected, entry.name)) {
            report.fail("U+{X:0>4}: the volume stores {x}, hfsName gives {x}", .{
                cp, entry.name[separator + 1 ..], expected[separator + 1 ..],
            });
        }
    }
    if (seen != created) report.fail("created {d} files, found {d}", .{ created, seen });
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

fn checkCatalogOrder(io: Io, arena: std.mem.Allocator, dir: Io.Dir, report: *Report) !usize {
    _ = arena;
    var created: usize = 0;
    for (1..0x110000) |i| {
        const cp: u21 = @intCast(i);
        if (!isSwept(cp, true)) continue;
        createEmpty(io, dir, catalogOrderName(cp).slice(), true) catch |err| {
            report.fail("U+{X:0>4}: cannot create a file: {t}", .{ cp, err });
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
            var prev_units: [unicode.max_name_units]u16 = undefined;
            var units: [unicode.max_name_units]u16 = undefined;
            const order = unicode.compareNames(
                try unicode.hfsNameBuf(&prev_units, catalogOrderName(prev).slice()),
                try unicode.hfsNameBuf(&units, catalogOrderName(cp).slice()),
            );
            if (order != .lt) {
                report.fail("the volume sorts U+{X:0>4} before U+{X:0>4}, compareNames says {t}", .{ prev, cp, order });
            }
        }
        prev_cp = cp;
    }
    if (seen != created) report.fail("created {d} files, found {d}", .{ created, seen });
    return created;
}

fn checkEquality(io: Io, arena: std.mem.Allocator, dir: Io.Dir, report: *Report) !usize {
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

    // Names that look alike and must stay different.
    for ([_][2][]const u8{
        .{ "x-\u{0130}", "x-i" }, // dotted capital I
        .{ "x-\u{0131}", "x-I" }, // dotless small i
        .{ "x-\u{00DF}", "x-ss" }, // sharp s
        .{ "y-\u{00AD}", "y-" }, // soft hyphen
        .{ "z-\u{200B}", "z-" }, // zero width space
        .{ "w-\u{2010}", "w-" }, // hyphen
        .{ "v-\u{212B}", "v-\u{00C5}" }, // angstrom sign stays composed
        .{ "u-\u{03C3}", "u-\u{03C2}" }, // final sigma
    }) |pair| {
        try checkPair(io, dir, report, pair[0], pair[1]);
        pairs += 1;
    }

    // Names that differ in composition, or in case under an accent, and
    // must be the same.
    for ([_][2][]const u8{
        .{ "t-\u{00E9}", "t-e\u{0301}" },
        .{ "s-\u{00C9}", "s-\u{00E9}" },
        .{ "r-\u{AC01}", "r-\u{1100}\u{1161}\u{11A8}" },
        .{ "q-a\u{0301}\u{0323}", "q-\u{1EA1}\u{0301}" },
    }) |pair| {
        try checkPair(io, dir, report, pair[0], pair[1]);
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
        report.fail("{x}: cannot create a file: {t}", .{ a, err });
        return;
    };
    const exists = if (createEmpty(io, dir, b, true)) false else |err| switch (err) {
        error.PathAlreadyExists => true,
        else => {
            report.fail("{x}: cannot create a file: {t}", .{ b, err });
            return;
        },
    };
    if (exists != equal) {
        report.fail("{x} and {x}: the volume says {s}, compareNames says {s}", .{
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
/// '/' swap undone.
fn posixName(arena: std.mem.Allocator, stored: []const u16) []const u8 {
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
            else => cp,
        };
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        out.appendSlice(arena, buf[0..len]) catch @panic("out of memory");
    }
    return out.items;
}
