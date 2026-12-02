// SPDX-License-Identifier: Apache-2.0

//! Unicode handling for HFS Plus file names: the form a name is stored in,
//! and the order the catalog keeps names in.
//!
//! Both follow Apple Technical Note TN1150, "HFS Plus Volume Format", and
//! neither may follow the Unicode standard as it evolves, since a volume
//! written today has to stay readable:
//!
//! - Names are stored fully decomposed, with combining marks in canonical
//!   order. The decompositions are those of Unicode 3.2, which Mac OS X 10.3
//!   and later use. Characters in U+2000..U+2FFF and U+F900..U+FAFF stay
//!   composed. Characters outside the Basic Multilingual Plane are left as
//!   they are: none is decomposed, and none counts as a combining mark.
//!   Hangul syllables become conjoining jamos.
//! - Names are ordered by TN1150's FastUnicodeCompare routine, which folds
//!   case with its own table and skips a few ignorable code points.
//!
//! Where the technote is silent, names are stored as macOS stores them, so
//! that macOS can open every file it lists. `zig build check-hfs-names`
//! compares this module with an HFS Plus volume on macOS.
//!
//! The tables are in `unicode_tables.zig`, which `zig build gen-unicode`
//! generates.

const std = @import("std");
const tables = @import("unicode_tables.zig");

pub const NameError = error{ InvalidUtf8, NameTooLong, OutOfMemory };

/// The most UTF-16 code units an HFS Plus name can hold.
pub const max_name_units = 255;

/// Converts a UTF-8 file name to the UTF-16 units HFS+ stores in a catalog key:
/// canonical decomposition as TN1150 specifies (leaving its excluded ranges
/// composed), and ':' stored in place of '/' as the Finder/POSIX swap requires.
/// Fails with NameTooLong past 255 UTF-16 units. Caller frees.
///
/// The swap goes both ways. macOS shows a stored '/' as ':' to POSIX
/// programs, so the POSIX name "a:b" is stored as "a/b". A '/' in `utf8`
/// cannot come from a POSIX name. It is stored as ':', which keeps the
/// mapping reversible.
///
/// Two more rules come from macOS and not from TN1150. U+2400, the symbol
/// for NUL, is stored as NUL, because that is how macOS spells a stored NUL
/// in a path. U+FFFE and U+FFFF fail with InvalidUtf8, because macOS takes
/// them for malformed input and would never look up a name that holds them.
pub fn hfsName(gpa: std.mem.Allocator, utf8: []const u8) NameError![]u16 {
    var buf: [max_name_units]u16 = undefined;
    return gpa.dupe(u16, try hfsNameBuf(&buf, utf8));
}

/// The same conversion as `hfsName`, into a caller's buffer. Returns the part
/// of `buf` that holds the name.
pub fn hfsNameBuf(buf: *[max_name_units]u16, utf8: []const u8) error{ InvalidUtf8, NameTooLong }![]u16 {
    const view = std.unicode.Utf8View.init(utf8) catch return error.InvalidUtf8;

    // Every character takes at least one unit, so a name that fits has at
    // most `max_name_units` characters.
    var name: Decomposed = .{};
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        switch (cp) {
            ':' => try name.append('/'),
            '/' => try name.append(':'),
            // A path cannot hold NUL, so macOS shows a stored NUL as U+2400,
            // the symbol for NUL, and stores U+2400 as NUL.
            0x2400 => try name.append(0),
            // macOS takes these two noncharacters for malformed input.
            0xFFFE, 0xFFFF => return error.InvalidUtf8,
            hangul.first_syllable...hangul.last_syllable => {
                // The arithmetic of the Unicode standard, section 3.12
                // (section 3.10 in the Unicode 2.0 book that TN1150 cites).
                const index = cp - hangul.first_syllable;
                try name.append(hangul.first_leading + index / hangul.syllables_per_leading);
                try name.append(hangul.first_vowel + index % hangul.syllables_per_leading / hangul.trailing_count);
                const trailing = index % hangul.trailing_count;
                if (trailing != 0) try name.append(hangul.trailing_base + trailing);
            },
            else => if (decomposition(cp)) |chars| {
                for (chars) |c| try name.append(c);
            } else {
                try name.append(cp);
            },
        }
    }

    var len: usize = 0;
    for (name.chars[0..name.len]) |cp| {
        if (cp < 0x10000) {
            buf[len] = @intCast(cp);
            len += 1;
        } else {
            const offset = cp - 0x10000;
            buf[len] = @intCast(0xD800 + (offset >> 10));
            buf[len + 1] = @intCast(0xDC00 + (offset & 0x3FF));
            len += 2;
        }
    }
    return buf[0..len];
}

/// A name being built: decomposed characters, kept in canonical order.
const Decomposed = struct {
    chars: [max_name_units]u21 = undefined,
    len: usize = 0,
    /// How many UTF-16 code units `chars` encodes to.
    units: usize = 0,

    fn append(name: *Decomposed, cp: u21) error{NameTooLong}!void {
        const units: usize = if (cp < 0x10000) 1 else 2;
        if (name.units + units > max_name_units) return error.NameTooLong;
        name.units += units;

        // Canonical ordering: a combining mark moves in front of any marks
        // of a higher class that come directly before it. Marks of the same
        // class keep their order, and a class of zero stops the move.
        var i = name.len;
        const class = combiningClass(cp);
        if (class != 0) {
            while (i > 0 and combiningClass(name.chars[i - 1]) > class) : (i -= 1) {
                name.chars[i] = name.chars[i - 1];
            }
        }
        name.chars[i] = cp;
        name.len += 1;
    }
};

const hangul = struct {
    const first_syllable = 0xAC00;
    const last_syllable = 0xD7A3;
    const first_leading = 0x1100;
    const first_vowel = 0x1161;
    /// One before the first trailing consonant, since a syllable may have none.
    const trailing_base = 0x11A7;
    const trailing_count = 28;
    const syllables_per_leading = 21 * trailing_count;
};

/// The full decomposition of `cp`, or null if HFS Plus stores it as it is.
fn decomposition(cp: u21) ?[]const u16 {
    const all = &tables.decompositions;
    // Characters outside the Basic Multilingual Plane are never decomposed.
    if (cp < all[0].cp or cp > 0xFFFF) return null;
    const index = std.sort.binarySearch(tables.Decomposition, all, @as(u16, @intCast(cp)), struct {
        fn order(key: u16, d: tables.Decomposition) std.math.Order {
            return std.math.order(key, d.cp);
        }
    }.order) orelse return null;
    return all[index].to;
}

/// The canonical combining class HFS Plus gives `cp`: its class in Unicode
/// 3.2 if it is in the Basic Multilingual Plane, and zero otherwise. Zero
/// marks a base character, which combining marks do not move past.
pub fn combiningClass(cp: u21) u8 {
    const all = &tables.combining_classes;
    if (cp < all[0].first or cp > 0xFFFF) return 0;
    const index = std.sort.binarySearch(tables.CombiningClassRange, all, @as(u16, @intCast(cp)), struct {
        fn order(key: u16, r: tables.CombiningClassRange) std.math.Order {
            if (key < r.first) return .lt;
            if (key > r.last) return .gt;
            return .eq;
        }
    }.order) orelse return 0;
    return all[index].class;
}

/// Orders two catalog key names the way HFS+ (case-insensitive) requires:
/// TN1150 FastUnicodeCompare, including its case folding and ignorable code points.
///
/// Names that differ only in case or in ignorable code points compare equal.
/// A catalog cannot hold two such names in one folder.
pub fn compareNames(a: []const u16, b: []const u16) std.math.Order {
    var a_rest = a;
    var b_rest = b;
    while (true) {
        const a_unit = nextFolded(&a_rest);
        const b_unit = nextFolded(&b_rest);
        if (a_unit != b_unit) return std.math.order(a_unit, b_unit);
        if (a_unit == 0) return .eq;
    }
}

/// Takes the next unit that is not ignored off the front of `rest` and
/// returns it folded. Returns zero at the end of the name. No unit folds to
/// zero without being ignored, because the table folds NUL to 0xFFFF.
fn nextFolded(rest: *[]const u16) u16 {
    while (rest.len != 0) {
        const folded = foldUnit(rest.*[0]);
        rest.* = rest.*[1..];
        if (folded != 0) return folded;
    }
    return 0;
}

/// Folds one UTF-16 code unit as FastUnicodeCompare does. Zero means the
/// comparison ignores the unit.
pub fn foldUnit(unit: u16) u16 {
    const page = fold_pages[unit >> 8];
    if (page == 0) return unit;
    return fold_subtables[page - 1][unit & 0xFF];
}

/// The layout TN1150 gives its table: one entry for each high byte, which is
/// zero when no unit with that high byte changes, or else one more than the
/// index of a 256-entry subtable.
const fold_pages: [256]u8 = fold_layout.pages;
const fold_subtables = fold_layout.subtables;

const fold_layout = layout: {
    @setEvalBranchQuota(20 * tables.case_folds.len + 10_000);

    var pages: [256]u8 = @splat(0);
    var count: usize = 0;
    for (tables.case_folds) |f| {
        if (pages[f.from >> 8] == 0) {
            count += 1;
            pages[f.from >> 8] = count;
        }
    }

    var subtables: [count][256]u16 = undefined;
    for (pages, 0..) |page, high| {
        if (page == 0) continue;
        for (&subtables[page - 1], 0..) |*folded, low| folded.* = high << 8 | low;
    }
    for (tables.case_folds) |f| subtables[pages[f.from >> 8] - 1][f.from & 0xFF] = f.to;

    const final = subtables;
    break :layout .{ .pages = pages, .subtables = final };
};

const testing = std.testing;

fn expectName(expected: []const u16, utf8: []const u8) !void {
    const name = try hfsName(testing.allocator, utf8);
    defer testing.allocator.free(name);
    try testing.expectEqualSlices(u16, expected, name);
}

fn expectOrder(expected: std.math.Order, a: []const u16, b: []const u16) !void {
    try testing.expectEqual(expected, compareNames(a, b));
    try testing.expectEqual(expected.invert(), compareNames(b, a));
}

/// Compares two UTF-8 names as a catalog would: converted, then ordered.
fn expectNameOrder(expected: std.math.Order, a: []const u8, b: []const u8) !void {
    var a_buf: [max_name_units]u16 = undefined;
    var b_buf: [max_name_units]u16 = undefined;
    try expectOrder(expected, try hfsNameBuf(&a_buf, a), try hfsNameBuf(&b_buf, b));
}

/// `count` copies of `s`, end to end.
fn repeat(comptime s: []const u8, comptime count: usize) *const [s.len * count]u8 {
    const copies = comptime copies: {
        var out: [s.len * count]u8 = undefined;
        for (0..count) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        break :copies out;
    };
    return &copies;
}

test "ASCII names are stored as they are" {
    try expectName(&.{ 'R', 'e', 'a', 'd', ' ', 'M', 'e', '.', 't', 'x', 't' }, "Read Me.txt");
    try expectName(&.{}, "");
    // HFS Plus allows NUL in a name.
    try expectName(&.{ 'a', 0, 'b' }, "a\x00b");
}

test "precomposed and decomposed forms give the same name" {
    // TN1150's own example: U+00E9 must be stored as U+0065 U+0301.
    try expectName(&.{ 0x0065, 0x0301 }, "\u{00E9}");
    try expectName(&.{ 0x0065, 0x0301 }, "e\u{0301}");
    try expectName(&.{ 'c', 'a', 'f', 0x0065, 0x0301, '.', 'a', 'p', 'p' }, "caf\u{00E9}.app");
    try expectName(&.{ 0x0041, 0x030A }, "\u{00C5}");
    try expectName(&.{ 0x30AB, 0x3099 }, "\u{30AC}"); // katakana GA
}

test "decomposition is recursive" {
    // U+01D5 maps to U+00DC U+0304, and U+00DC maps to U+0055 U+0308.
    try expectName(&.{ 0x0055, 0x0308, 0x0304 }, "\u{01D5}");
    // U+1F82 maps through U+1F80 and U+1F00.
    try expectName(&.{ 0x03B1, 0x0313, 0x0300, 0x0345 }, "\u{1F82}");
    try expectName(&.{ 0x03B9, 0x0308, 0x0301 }, "\u{0390}");
    // U+01FA maps to U+00C5 U+0301.
    try expectName(&.{ 0x0041, 0x030A, 0x0301 }, "\u{01FA}");
}

test "characters that map to a single character are replaced" {
    try expectName(&.{0x0300}, "\u{0340}");
    try expectName(&.{0x003B}, "\u{037E}"); // Greek question mark
    try expectName(&.{0x00B7}, "\u{0387}");
    // U+1F71 maps to U+03AC, which maps to U+03B1 U+0301.
    try expectName(&.{ 0x03B1, 0x0301 }, "\u{1F71}");
}

test "combining marks are put in canonical order" {
    // Acute is class 230 and dot below is class 220, so dot below goes first.
    try expectName(&.{ 'a', 0x0323, 0x0301 }, "a\u{0301}\u{0323}");
    try expectName(&.{ 'a', 0x0323, 0x0301 }, "a\u{0323}\u{0301}");
    try expectName(&.{ 'a', 0x0323, 0x0301 }, "\u{1EA1}\u{0301}");
    // A mark moves in front of the marks of a decomposed character.
    try expectName(&.{ 'e', 0x0323, 0x0301 }, "\u{00E9}\u{0323}");
    // Cedilla is 202, dot below 220, acute 230, iota subscript 240.
    try expectName(&.{ 'a', 0x0327, 0x0323, 0x0301, 0x0345 }, "a\u{0345}\u{0301}\u{0323}\u{0327}");
}

test "marks of the same class keep their order" {
    try expectName(&.{ 'a', 0x0301, 0x0300 }, "a\u{0301}\u{0300}");
    try expectName(&.{ 'a', 0x0300, 0x0301 }, "a\u{0300}\u{0301}");
    try expectName(&.{ 'a', 0x0323, 0x0301, 0x0300 }, "a\u{0301}\u{0300}\u{0323}");
}

test "marks outside the BMP are not reordered" {
    // U+1D165, a musical stem, has class 216 in Unicode 3.2. macOS gives
    // every character outside the BMP class zero, so it acts as a base.
    try expectName(&.{ 'a', 0x0301, 0xD834, 0xDD65 }, "a\u{0301}\u{1D165}");
    try expectName(&.{ 'a', 0xD834, 0xDD65, 0x0334 }, "a\u{1D165}\u{0334}");
    try expectName(&.{ 'a', 0xD834, 0xDD6D, 0xD834, 0xDD65 }, "a\u{1D16D}\u{1D165}");
    // Marks on either side of it are not sorted across it.
    try expectName(&.{ 'a', 0x0301, 0xD834, 0xDD65, 0x0323 }, "a\u{0301}\u{1D165}\u{0323}");
}

test "marks do not move past a base character" {
    try expectName(&.{ 0x0301, 'a', 0x0323 }, "\u{0301}a\u{0323}");
    try expectName(&.{ 'a', 0x0301, 'b', 0x0323 }, "a\u{0301}b\u{0323}");
}

test "Hangul syllables become conjoining jamos" {
    try expectName(&.{ 0x1100, 0x1161 }, "\u{AC00}"); // first syllable, no trailing consonant
    try expectName(&.{ 0x1100, 0x1161, 0x11A8 }, "\u{AC01}");
    try expectName(&.{ 0x1112, 0x1175, 0x11C2 }, "\u{D7A3}"); // last syllable
    try expectName(&.{ 0x1112, 0x1161, 0x11AB, 0x1100, 0x1173, 0x11AF }, "\u{D55C}\u{AE00}");
    // Jamos stay as they are, and so do the neighbours of the syllable block.
    try expectName(&.{ 0x1100, 0x1161, 0x11A8 }, "\u{1100}\u{1161}\u{11A8}");
    try expectName(&.{ 0xABFF, 0xD7A4 }, "\u{ABFF}\u{D7A4}");
}

test "characters in the excluded ranges stay composed" {
    // U+2000..U+2FFF: each of these has a canonical decomposition in Unicode.
    try expectName(&.{0x212B}, "\u{212B}"); // angstrom sign
    try expectName(&.{0x2126}, "\u{2126}"); // ohm sign
    try expectName(&.{0x2260}, "\u{2260}"); // not equal to
    try expectName(&.{0x2000}, "\u{2000}"); // en quad
    try expectName(&.{0x2ADC}, "\u{2ADC}"); // forking
    // U+F900..U+FAFF: CJK compatibility ideographs.
    try expectName(&.{0xF900}, "\u{F900}");
    try expectName(&.{0xFA2D}, "\u{FA2D}");
}

test "characters outside the BMP stay composed" {
    // The supplementary CJK compatibility ideographs, which QA1173 names.
    try expectName(&.{ 0xD87E, 0xDC00 }, "\u{2F800}");
    try expectName(&.{ 0xD87E, 0xDE1D }, "\u{2FA1D}");
    // Musical symbols. Unicode 3.2 decomposes these, and macOS does not.
    try expectName(&.{ 0xD834, 0xDD5E }, "\u{1D15E}");
    try expectName(&.{ 0xD834, 0xDDC0 }, "\u{1D1C0}");
}

test "characters next to the excluded ranges are decomposed" {
    try expectName(&.{ 0x03C9, 0x0342, 0x0345 }, "\u{1FF7}");
    try expectName(&.{ 0x304B, 0x3099 }, "\u{304C}"); // hiragana GA
    // Hebrew presentation forms, just past the compatibility ideographs.
    try expectName(&.{ 0x05D9, 0x05B4 }, "\u{FB1D}");
    try expectName(&.{ 0x05E9, 0x05BC, 0x05C1 }, "\u{FB2C}");
}

test "characters outside the BMP are stored as surrogate pairs" {
    try expectName(&.{ 0xD83D, 0xDE00 }, "\u{1F600}");
    try expectName(&.{ 0xD800, 0xDC00, 0xDBFF, 0xDFFF }, "\u{10000}\u{10FFFF}");
}

test "the symbol for NUL is stored as NUL" {
    // macOS cannot pass NUL in a path, so it shows a stored NUL as U+2400
    // and stores U+2400 as NUL.
    try expectName(&.{ 'a', 0, 'b' }, "a\u{2400}b");
    try expectName(&.{0}, "\u{2400}");
    // The neighbours of U+2400 are stored as they are.
    try expectName(&.{ 0x23FF, 0x2401 }, "\u{23FF}\u{2401}");
    // So the symbol sorts where NUL does: after everything else.
    try expectNameOrder(.gt, "\u{2400}", "\u{FFFD}");
}

test "U+FFFE and U+FFFF are rejected" {
    // macOS takes these two for malformed input and stores an escaped form
    // of their bytes, so no name can hold them.
    try testing.expectError(error.InvalidUtf8, hfsName(testing.allocator, "\u{FFFE}"));
    try testing.expectError(error.InvalidUtf8, hfsName(testing.allocator, "name\u{FFFF}.txt"));
    // Other noncharacters are stored as they are.
    try expectName(&.{ 0xFDD0, 0xFFFD }, "\u{FDD0}\u{FFFD}");
    try expectName(&.{ 0xD83F, 0xDFFE, 0xDBFF, 0xDFFF }, "\u{1FFFE}\u{10FFFF}");
}

test "decompositions added after Unicode 3.2 are not applied" {
    try expectName(&.{0x1B06}, "\u{1B06}"); // Balinese, Unicode 5.0
    try expectName(&.{ 0xD804, 0xDC9A }, "\u{1109A}"); // Kaithi, Unicode 5.2
}

test "':' and '/' are swapped" {
    try expectName(&.{ 'a', '/', 'b' }, "a:b");
    try expectName(&.{ 'a', ':', 'b' }, "a/b");
    try expectName(&.{ ':', '/', '/', ':' }, "/::/");
    try expectName(&.{ '1', '2', '/', '0', '0', ' ', 'n', 'o', 'o', 'n' }, "12:00 noon");
}

test "invalid UTF-8 is rejected" {
    for ([_][]const u8{
        "\x80", // continuation byte with no lead
        "a\xC3", // truncated two-byte sequence
        "\xE2\x82", // truncated three-byte sequence
        "\xC0\xAF", // overlong '/'
        "\xE0\x80\xAF", // overlong '/'
        "\xED\xA0\x80", // UTF-16 surrogate
        "\xF4\x90\x80\x80", // past U+10FFFF
        "\xFF",
        "ok\xC3\x28", // bad continuation byte
    }) |bad| {
        try testing.expectError(error.InvalidUtf8, hfsName(testing.allocator, bad));
    }
}

test "a name may hold 255 UTF-16 units and no more" {
    const ascii: [256]u8 = @splat('a');
    const fits = try hfsName(testing.allocator, ascii[0..255]);
    defer testing.allocator.free(fits);
    try testing.expectEqual(@as(usize, 255), fits.len);
    try testing.expectError(error.NameTooLong, hfsName(testing.allocator, &ascii));
}

test "the limit counts units after decomposition" {
    // Each U+00E9 is two bytes of UTF-8, one character, and two stored units.
    const e_acute = repeat("\u{00E9}", 128);
    try testing.expectError(error.NameTooLong, hfsName(testing.allocator, e_acute));
    const fits = try hfsName(testing.allocator, "a" ++ repeat("\u{00E9}", 127));
    defer testing.allocator.free(fits);
    try testing.expectEqual(@as(usize, 255), fits.len);

    // Each Hangul syllable with a trailing consonant is three units.
    const syllables = try hfsName(testing.allocator, repeat("\u{AC01}", 85));
    defer testing.allocator.free(syllables);
    try testing.expectEqual(@as(usize, 255), syllables.len);
    try testing.expectError(error.NameTooLong, hfsName(testing.allocator, repeat("\u{AC01}", 85) ++ "a"));
}

test "the limit counts a surrogate pair as two units" {
    const fits = try hfsName(testing.allocator, repeat("\u{1F600}", 127) ++ "a");
    defer testing.allocator.free(fits);
    try testing.expectEqual(@as(usize, 255), fits.len);
    try testing.expectError(error.NameTooLong, hfsName(testing.allocator, repeat("\u{1F600}", 128)));
    try testing.expectError(error.NameTooLong, hfsName(testing.allocator, "aa" ++ repeat("\u{1F600}", 127)));
}

test "hfsName reports allocation failure" {
    try testing.expectError(error.OutOfMemory, hfsName(testing.failing_allocator, "name"));
}

test "hfsNameBuf converts into the caller's buffer" {
    var buf: [max_name_units]u16 = undefined;
    const name = try hfsNameBuf(&buf, "\u{00E9}:");
    try testing.expectEqualSlices(u16, &.{ 0x0065, 0x0301, '/' }, name);
    try testing.expectEqual(@as([*]u16, &buf), name.ptr);
}

test "compareNames treats case as equal" {
    try expectOrder(.eq, &.{'a'}, &.{'A'});
    try expectOrder(.eq, &.{ 'R', 'E', 'A', 'D', 'M', 'E' }, &.{ 'r', 'e', 'a', 'd', 'm', 'e' });
    try expectOrder(.eq, &.{ 'A', 'b' }, &.{ 'a', 'B' });
    try expectOrder(.eq, &.{}, &.{});
}

test "compareNames folds case beyond ASCII" {
    try expectOrder(.eq, &.{0x00C6}, &.{0x00E6}); // AE ligature
    try expectOrder(.eq, &.{0x0391}, &.{0x03B1}); // Greek alpha
    try expectOrder(.eq, &.{0x0410}, &.{0x0430}); // Cyrillic a
    try expectOrder(.eq, &.{0x10A0}, &.{0x10D0}); // Georgian an
    try expectOrder(.eq, &.{0x2160}, &.{0x2170}); // Roman numeral one
    try expectOrder(.eq, &.{0xFF21}, &.{0xFF41}); // fullwidth A
    // All three forms of DZ with caron fold to the small one.
    try expectOrder(.eq, &.{0x01C4}, &.{0x01C6});
    try expectOrder(.eq, &.{0x01C5}, &.{0x01C6});
}

test "compareNames does not fold what TN1150's table leaves alone" {
    // Dotted capital I and dotless small i have no case mapping in the table.
    try expectOrder(.gt, &.{0x0130}, &.{'i'});
    try expectOrder(.gt, &.{0x0131}, &.{'I'});
    try expectOrder(.lt, &.{0x0130}, &.{0x0131});
    // Sharp s is not "ss".
    try expectOrder(.gt, &.{0x00DF}, &.{ 's', 's' });
    // Precomposed letters are illegal in stored names, so the table has no
    // folding for them.
    try expectOrder(.lt, &.{0x00C9}, &.{0x00E9});
}

test "compareNames orders by folded code unit" {
    try expectOrder(.lt, &.{'a'}, &.{'b'});
    try expectOrder(.lt, &.{'a'}, &.{'B'});
    try expectOrder(.lt, &.{'A'}, &.{'b'});
    // Upper case letters fold to lower case, so they sort after '[' and '_',
    // which lie between the two cases in ASCII.
    try expectOrder(.gt, &.{'Z'}, &.{'['});
    try expectOrder(.gt, &.{'Z'}, &.{'_'});
    try expectOrder(.gt, &.{'A'}, &.{'^'});
    try expectOrder(.lt, &.{'Z'}, &.{'{'});
    try expectOrder(.lt, &.{'9'}, &.{'A'});
}

test "compareNames looks past a folded tie to the next difference" {
    try expectOrder(.lt, &.{ 'A', 'b' }, &.{ 'a', 'C' });
    try expectOrder(.gt, &.{ 'a', 'C' }, &.{ 'A', 'B' });
    try expectOrder(.lt, &.{ 'F', 'O', 'O', '1' }, &.{ 'f', 'o', 'o', '2' });
}

test "compareNames sorts a name before any longer name it starts" {
    try expectOrder(.lt, &.{}, &.{'a'});
    try expectOrder(.lt, &.{ 'a', 'b', 'c' }, &.{ 'A', 'B', 'C', 'D' });
    try expectOrder(.lt, &.{ 'a', 'b', 'c' }, &.{ 'a', 'b', 'c', ' ' });
}

test "compareNames skips ignorable code points" {
    // Zero width non-joiner, at each position.
    try expectOrder(.eq, &.{ 'a', 0x200C, 'b' }, &.{ 'a', 'b' });
    try expectOrder(.eq, &.{ 0x200C, 'a', 'b' }, &.{ 'a', 'b' });
    try expectOrder(.eq, &.{ 'a', 'b', 0x200C }, &.{ 'a', 'b' });
    try expectOrder(.eq, &.{ 0x200C, 0x200D, 0xFEFF }, &.{});
    try expectOrder(.eq, &.{ 'a', 0x200E, 0x202A, 0x206F, 0xFEFF, 'B' }, &.{ 0x200F, 'A', 'b' });
    // Ignorables do not hide a real difference.
    try expectOrder(.lt, &.{ 'a', 0x200C, 'b' }, &.{ 'a', 'c' });
    try expectOrder(.lt, &.{ 'a', 0x200C }, &.{ 'a', 'b' });
    try expectOrder(.gt, &.{ 0x200C, 'b' }, &.{'a'});
}

test "compareNames ignores exactly the code points TN1150 maps to zero" {
    const ignorable = [_]u16{
        0x200C, 0x200D, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D,
        0x202E, 0x206A, 0x206B, 0x206C, 0x206D, 0x206E, 0x206F, 0xFEFF,
    };
    var count: usize = 0;
    for (0..0x10000) |unit| {
        if (foldUnit(@intCast(unit)) == 0) {
            try testing.expect(std.mem.findScalar(u16, &ignorable, @intCast(unit)) != null);
            count += 1;
        }
    }
    try testing.expectEqual(ignorable.len, count);
    // The neighbours of the ignorable ranges are significant.
    try expectOrder(.gt, &.{ 'a', 0x200B }, &.{'a'});
    try expectOrder(.gt, &.{ 'a', 0x2010 }, &.{'a'});
    try expectOrder(.gt, &.{ 'a', 0x00AD }, &.{'a'}); // soft hyphen
}

test "compareNames sorts NUL after every other code unit" {
    // The table maps U+0000 to 0xFFFF, so that zero can mean "ignored".
    try expectOrder(.gt, &.{0}, &.{});
    try expectOrder(.gt, &.{0}, &.{0xFFFE});
    try expectOrder(.gt, &.{ 'a', 0 }, &.{ 'a', 'z' });
    try expectOrder(.eq, &.{0}, &.{0xFFFF});
}

test "compareNames compares UTF-16 code units, not code points" {
    // U+10000 is the pair D800 DC00, which sorts before U+FFEE.
    try expectOrder(.lt, &.{ 0xD800, 0xDC00 }, &.{0xFFEE});
    try expectOrder(.lt, &.{ 0xD83D, 0xDE00 }, &.{ 0xD83D, 0xDE01 });
}

test "foldUnit matches a direct lookup in the generated case folds" {
    var next: usize = 0;
    for (0..0x10000) |i| {
        const unit: u16 = @intCast(i);
        var expected = unit;
        if (next < tables.case_folds.len and tables.case_folds[next].from == unit) {
            expected = tables.case_folds[next].to;
            next += 1;
        }
        try testing.expectEqual(expected, foldUnit(unit));
    }
    try testing.expectEqual(tables.case_folds.len, next);
}

test "names that differ in case or composition are the same catalog key" {
    try expectNameOrder(.eq, "\u{00C9}cole", "\u{00E9}COLE");
    try expectNameOrder(.eq, "\u{00C9}cole", "e\u{0301}cole");
    try expectNameOrder(.eq, "\u{01C4}", "\u{01C6}");
    try expectNameOrder(.eq, "Info.plist", "INFO.PLIST");
    try expectNameOrder(.lt, "Info.plist", "PkgInfo");
    // 'e' with acute sorts after 'e' and before 'f'.
    try expectNameOrder(.lt, "e", "\u{00E9}");
    try expectNameOrder(.lt, "\u{00E9}", "f");
}

test "sorting with compareNames gives catalog order" {
    var names = [_][]const u16{
        &.{ 'b', '.', 't', 'x', 't' },
        &.{ '_', 'x' },
        &.{'Z'},
        &.{ 'a', 'B' },
        &.{'A'},
        &.{ 'a', 0x200C, 'a' },
        &.{0x00E6},
        &.{ 'Z', 'a' },
        &.{0},
    };
    std.mem.sort([]const u16, &names, {}, struct {
        fn lessThan(_: void, a: []const u16, b: []const u16) bool {
            return compareNames(a, b) == .lt;
        }
    }.lessThan);
    const expected = [_][]const u16{
        &.{ '_', 'x' },
        &.{'A'},
        &.{ 'a', 0x200C, 'a' },
        &.{ 'a', 'B' },
        &.{ 'b', '.', 't', 'x', 't' },
        &.{'Z'},
        &.{ 'Z', 'a' },
        &.{0x00E6},
        &.{0},
    };
    for (expected, names) |e, n| try testing.expectEqualSlices(u16, e, n);
}

test "every generated decomposition is applied, and is itself fully decomposed" {
    var buf: [max_name_units]u16 = undefined;
    var utf8: [16]u8 = undefined;
    for (tables.decompositions) |d| {
        const cp_len = try std.unicode.utf8Encode(d.cp, &utf8);
        try testing.expectEqualSlices(u16, d.to, try hfsNameBuf(&buf, utf8[0..cp_len]));

        // Converting the decomposed form changes nothing.
        var decomposed_len: usize = 0;
        for (d.to) |unit| decomposed_len += try std.unicode.utf8Encode(unit, utf8[decomposed_len..]);
        try testing.expectEqualSlices(u16, d.to, try hfsNameBuf(&buf, utf8[0..decomposed_len]));
    }
}
