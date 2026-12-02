// SPDX-License-Identifier: Apache-2.0

//! Generates `src/unicode_tables.zig`, the tables behind HFS Plus file name
//! handling in `src/unicode.zig`. Run it with `zig build gen-unicode`.
//!
//! The tables come from two inputs, both checked in under `tools/unicode/`:
//!
//! - `UnicodeData-3.2.0.trimmed.txt`: the lines of the Unicode Character
//!   Database file that carry a canonical decomposition or a canonical
//!   combining class.
//! - `hfsplus-casefold.txt`: the case folding of TN1150's FastUnicodeCompare.
//!
//! Two more commands refresh those inputs from the files their publishers
//! distribute. `tools/unicode/README.md` describes them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// The Unicode version whose decompositions HFS Plus froze. TN1150: "Mac OS X
/// version 10.3 and later use decompositions based on Unicode 3.2."
pub const unicode_version = "3.2.0";

pub const unicode_data_url = "https://www.unicode.org/Public/3.2-Update/UnicodeData-3.2.0.txt";
pub const tn1150_url = "https://developer.apple.com/library/archive/technotes/tn/tn1150.html";
pub const fast_unicode_compare_url = "https://developer.apple.com/library/archive/technotes/tn/downloads/tn1150.1.hqx";

pub const Range = struct { first: u21, last: u21 };

/// Characters HFS Plus leaves composed, whatever the Unicode Character
/// Database says. TN1150 gives the first two ranges.
///
/// The third is every character outside the Basic Multilingual Plane. Apple's
/// Technical Q&A QA1173 names only U+2F800..U+2FAFF, the supplementary CJK
/// compatibility ideographs. macOS also leaves composed the only other such
/// characters that Unicode 3.2 decomposes, a few musical symbols in
/// U+1D15E..U+1D1C0, which `zig build check-hfs-names` confirms.
pub const excluded_ranges = [_]Range{
    .{ .first = 0x2000, .last = 0x2FFF },
    .{ .first = 0xF900, .last = 0xFAFF },
    .{ .first = 0x10000, .last = 0x10FFFF },
};

pub fn isExcluded(cp: u21) bool {
    for (excluded_ranges) |r| {
        if (cp >= r.first and cp <= r.last) return true;
    }
    return false;
}

pub const Error = error{
    /// A line of the Unicode data is not in UnicodeData.txt format.
    BadUnicodeData,
    /// A decomposition refers back to itself.
    DecompositionCycle,
    /// A line of the case folding file is malformed or out of order.
    BadCaseFolding,
    /// The C source holds no well-formed `gLowerCaseTable`.
    BadLowerCaseTable,
} || Allocator.Error || Writer.Error;

/// One line of UnicodeData.txt, reduced to the fields used here.
const Character = struct {
    cp: u21,
    /// Canonical combining class, field 3.
    class: u8,
    /// Canonical decomposition mapping, field 5. Empty if the character has
    /// none, or only a compatibility mapping.
    mapping: []const u21,
    /// Whether the line is one end of a `<..., First>` to `<..., Last>` range.
    range_end: bool,
};

/// Parses one line. Returns null for blank lines and `#` comments, which the
/// trimmed file uses for its header.
fn parseCharacter(arena: Allocator, raw_line: []const u8) Error!?Character {
    const line = std.mem.trim(u8, raw_line, " \t\r");
    if (line.len == 0 or line[0] == '#') return null;

    var fields = std.mem.splitScalar(u8, line, ';');
    const code = fields.next() orelse return error.BadUnicodeData;
    const name = fields.next() orelse return error.BadUnicodeData;
    _ = fields.next() orelse return error.BadUnicodeData; // general category
    const class = fields.next() orelse return error.BadUnicodeData;
    _ = fields.next() orelse return error.BadUnicodeData; // bidirectional category
    const decomposition = fields.next() orelse return error.BadUnicodeData;

    var mapping: std.ArrayList(u21) = .empty;
    // A leading <tag> marks a compatibility mapping, which HFS Plus ignores.
    if (decomposition.len != 0 and decomposition[0] != '<') {
        var codes = std.mem.tokenizeScalar(u8, decomposition, ' ');
        while (codes.next()) |c| {
            try mapping.append(arena, std.fmt.parseInt(u21, c, 16) catch return error.BadUnicodeData);
        }
    }

    return .{
        .cp = std.fmt.parseInt(u21, code, 16) catch return error.BadUnicodeData,
        .class = std.fmt.parseInt(u8, class, 10) catch return error.BadUnicodeData,
        .mapping = try mapping.toOwnedSlice(arena),
        .range_end = std.mem.endsWith(u8, name, ", First>") or std.mem.endsWith(u8, name, ", Last>"),
    };
}

/// Whether HFS Plus gives this character a combining class. It does so only
/// in the Basic Multilingual Plane: macOS does not reorder the combining
/// marks of the other planes, which in Unicode 3.2 are musical symbols in
/// U+1D165..U+1D1AD. `zig build check-hfs-names` confirms this.
fn hasClass(c: Character) bool {
    return c.class != 0 and c.cp <= 0xFFFF;
}

/// Whether the tables need this character's line.
fn isNeeded(c: Character) bool {
    return hasClass(c) or (c.mapping.len != 0 and !isExcluded(c.cp));
}

/// Writes the trimmed copy of UnicodeData.txt: a header, then every needed
/// line, unchanged. `arena` is used for scratch memory that is never freed.
pub fn writeTrimmedUnicodeData(arena: Allocator, w: *Writer, unicode_data: []const u8) Error!void {
    try w.print(
        \\# Trimmed copy of UnicodeData-{[version]s}.txt from the Unicode Character Database.
        \\#
        \\# Source: {[url]s}
        \\# Copyright (c) 1991-2026 Unicode, Inc. Distributed under the Unicode License V3,
        \\# https://www.unicode.org/license.txt, reproduced in the NOTICE file.
        \\#
        \\# Written by `zig build gen-unicode -Dunicode-data=<UnicodeData-{[version]s}.txt>`.
        \\# Do not edit.
        \\#
        \\# Kept, unchanged, is every line whose character has either
        \\#   - a non-zero canonical combining class (field 3) and a code point in the
        \\#     Basic Multilingual Plane, or
        \\#   - a canonical decomposition (field 5 with no <tag>) and a code point
        \\#     outside the ranges that HFS Plus leaves composed:
        \\
    , .{ .version = unicode_version, .url = unicode_data_url });
    for (excluded_ranges) |r| try w.print("#       U+{X:0>4}..U+{X:0>4}\n", .{ r.first, r.last });
    try w.writeAll(
        \\# Lines starting with '#' are not part of the Unicode data.
        \\
    );

    var lines = std.mem.splitScalar(u8, unicode_data, '\n');
    while (lines.next()) |line| {
        const c = try parseCharacter(arena, line) orelse continue;
        if (!isNeeded(c)) continue;
        try w.writeAll(std.mem.trimEnd(u8, line, "\r"));
        try w.writeByte('\n');
    }
}

const CaseFold = struct { from: u16, to: u16 };

/// Reads `gLowerCaseTable` out of TN1150's FastUnicodeCompare.c and writes it
/// as the case folding file: one line per code unit that does not fold to
/// itself. `arena` is used for scratch memory that is never freed.
pub fn writeCaseFolding(arena: Allocator, w: *Writer, c_source: []const u8) Error!void {
    const table = try parseLowerCaseTable(arena, c_source);

    try w.print(
        \\# HFS Plus case folding, as defined by the FastUnicodeCompare routine in
        \\# Apple Technical Note TN1150, "HFS Plus Volume Format".
        \\#
        \\# Source: gLowerCaseTable in FastUnicodeCompare.c, which the technote offers
        \\# for download:
        \\#   {s}
        \\#   {s}
        \\#
        \\# Written by `zig build gen-unicode -Dfast-unicode-compare=<FastUnicodeCompare.c>`.
        \\# Do not edit.
        \\#
        \\# Each line is "<UTF-16 code unit>; <folded code unit>" in hexadecimal.
        \\# A code unit that folds to 0000 is ignored when names are compared.
        \\# Code units that are not listed fold to themselves.
        \\
    , .{ tn1150_url, fast_unicode_compare_url });

    for (0..256) |high| {
        const subtable = table[high];
        if (subtable == 0) continue;
        if (@as(usize, subtable) + 256 > table.len) return error.BadLowerCaseTable;
        for (table[subtable..][0..256], 0..) |folded, low| {
            const unit = high << 8 | low;
            if (folded != unit) try w.print("{X:0>4}; {X:0>4}\n", .{ unit, folded });
        }
    }
}

/// Returns the initializer of `gLowerCaseTable` as numbers.
fn parseLowerCaseTable(arena: Allocator, c_source: []const u8) Error![]const u16 {
    const code = try stripComments(arena, c_source);
    const name = std.mem.find(u8, code, "gLowerCaseTable[]") orelse return error.BadLowerCaseTable;
    const open = std.mem.findScalarPos(u8, code, name, '{') orelse return error.BadLowerCaseTable;
    const close = std.mem.findScalarPos(u8, code, open, '}') orelse return error.BadLowerCaseTable;

    var table: std.ArrayList(u16) = .empty;
    var tokens = std.mem.tokenizeAny(u8, code[open + 1 .. close], ", \t\r\n");
    while (tokens.next()) |token| {
        if (!std.mem.startsWith(u8, token, "0x")) return error.BadLowerCaseTable;
        try table.append(arena, std.fmt.parseInt(u16, token[2..], 16) catch return error.BadLowerCaseTable);
    }
    // 256 high-byte entries, then whole 256-entry subtables.
    if (table.items.len < 256 or table.items.len % 256 != 0) return error.BadLowerCaseTable;
    return table.toOwnedSlice(arena);
}

/// Removes `/* */` and `//` comments. The file has classic Mac OS line
/// endings, so a line comment ends at a carriage return or a line feed.
fn stripComments(arena: Allocator, c_source: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < c_source.len) {
        if (std.mem.startsWith(u8, c_source[i..], "/*")) {
            const end = std.mem.findPos(u8, c_source, i + 2, "*/") orelse return error.BadLowerCaseTable;
            i = end + 2;
        } else if (std.mem.startsWith(u8, c_source[i..], "//")) {
            i = std.mem.findAnyPos(u8, c_source, i, "\r\n") orelse c_source.len;
        } else {
            try out.append(arena, c_source[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

fn parseCaseFolding(arena: Allocator, case_folding: []const u8) Error![]const CaseFold {
    var folds: std.ArrayList(CaseFold) = .empty;
    var lines = std.mem.splitScalar(u8, case_folding, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const semicolon = std.mem.findScalar(u8, line, ';') orelse return error.BadCaseFolding;
        const fold: CaseFold = .{
            .from = std.fmt.parseInt(u16, std.mem.trim(u8, line[0..semicolon], " "), 16) catch return error.BadCaseFolding,
            .to = std.fmt.parseInt(u16, std.mem.trim(u8, line[semicolon + 1 ..], " "), 16) catch return error.BadCaseFolding,
        };
        if (fold.from == fold.to) return error.BadCaseFolding;
        if (folds.items.len != 0 and folds.items[folds.items.len - 1].from >= fold.from) return error.BadCaseFolding;
        try folds.append(arena, fold);
    }
    return folds.toOwnedSlice(arena);
}

const Mappings = std.AutoHashMapUnmanaged(u21, []const u21);

/// Appends the full decomposition of `cp` to `out`: its mapping, with every
/// character of that mapping decomposed in turn. Excluded characters stay as
/// they are, even inside another character's mapping.
fn decompose(arena: Allocator, mappings: *const Mappings, cp: u21, out: *std.ArrayList(u21), depth: usize) Error!void {
    // The deepest chain in Unicode 3.2 is three mappings long.
    if (depth > 16) return error.DecompositionCycle;
    const mapping: ?[]const u21 = if (isExcluded(cp)) null else mappings.get(cp);
    if (mapping) |chars| {
        for (chars) |c| try decompose(arena, mappings, c, out, depth + 1);
    } else {
        try out.append(arena, cp);
    }
}

const ClassRange = struct { first: u21, last: u21, class: u8 };

/// Writes `src/unicode_tables.zig` from the Unicode data (trimmed or
/// complete, the output is the same) and the case folding file. `arena` is
/// used for scratch memory that is never freed.
pub fn writeTables(arena: Allocator, w: *Writer, unicode_data: []const u8, case_folding: []const u8) Error!void {
    var characters: std.ArrayList(Character) = .empty;
    var lines = std.mem.splitScalar(u8, unicode_data, '\n');
    while (lines.next()) |line| {
        const c = try parseCharacter(arena, line) orelse continue;
        // A range line stands for many characters. The ranges of Unicode 3.2
        // have no combining class and no mapping, so none is needed.
        if (c.range_end and isNeeded(c)) return error.BadUnicodeData;
        if (isNeeded(c)) try characters.append(arena, c);
    }
    std.mem.sort(Character, characters.items, {}, struct {
        fn lessThan(_: void, a: Character, b: Character) bool {
            return a.cp < b.cp;
        }
    }.lessThan);

    var mappings: Mappings = .empty;
    for (characters.items) |c| {
        if (c.mapping.len == 0 or isExcluded(c.cp)) continue;
        const entry = try mappings.getOrPut(arena, c.cp);
        if (entry.found_existing) return error.BadUnicodeData;
        entry.value_ptr.* = c.mapping;
    }

    var classes: std.ArrayList(ClassRange) = .empty;
    for (characters.items) |c| {
        if (!hasClass(c)) continue;
        if (classes.items.len != 0) {
            const prev = &classes.items[classes.items.len - 1];
            if (prev.last == c.cp) return error.BadUnicodeData;
            if (prev.last + 1 == c.cp and prev.class == c.class) {
                prev.last = c.cp;
                continue;
            }
        }
        try classes.append(arena, .{ .first = c.cp, .last = c.cp, .class = c.class });
    }

    const folds = try parseCaseFolding(arena, case_folding);

    try w.print(
        \\// SPDX-License-Identifier: Apache-2.0 AND Unicode-3.0
        \\//
        \\// Generated by tools/gen_unicode.zig. Do not edit. To regenerate, run
        \\// `zig build gen-unicode`.
        \\//
        \\// The decompositions and combining classes come from the Unicode Character
        \\// Database, version {[version]s}:
        \\//   {[ucd]s}
        \\// Copyright (c) 1991-2026 Unicode, Inc. Distributed under the Unicode License V3,
        \\// https://www.unicode.org/license.txt, reproduced in the NOTICE file.
        \\//
        \\// The case folding is the one that the FastUnicodeCompare routine of Apple
        \\// Technical Note TN1150, "HFS Plus Volume Format", defines:
        \\//   {[tn1150]s}
        \\
        \\//! Tables for HFS Plus file names. `unicode.zig` is the interface to them.
        \\
        \\pub const Decomposition = struct {{
        \\    cp: u16,
        \\    /// The full canonical decomposition of `cp`.
        \\    to: []const u16,
        \\}};
        \\
        \\pub const CombiningClassRange = struct {{
        \\    first: u16,
        \\    last: u16,
        \\    /// Canonical combining class of every character in the range.
        \\    class: u8,
        \\}};
        \\
        \\pub const CaseFold = struct {{
        \\    from: u16,
        \\    /// The folded code unit. Zero means the comparison ignores `from`.
        \\    to: u16,
        \\}};
        \\
        \\
    , .{ .version = unicode_version, .ucd = unicode_data_url, .tn1150 = tn1150_url });

    var longest: usize = 0;
    var full: std.ArrayList(u21) = .empty;
    var body: Writer.Allocating = .init(arena);
    for (characters.items) |c| {
        if (!mappings.contains(c.cp)) continue;
        full.clearRetainingCapacity();
        try decompose(arena, &mappings, c.cp, &full, 0);
        longest = @max(longest, full.items.len);
        // Only BMP characters are decomposed, and they decompose to BMP
        // characters, so the table can hold UTF-16 code units.
        for (full.items) |to| {
            if (to > 0xFFFF) return error.BadUnicodeData;
        }

        try body.writer.print("    .{{ .cp = 0x{X:0>4}, .to = &.{{", .{c.cp});
        // zig fmt puts no spaces inside the braces of a one-element list.
        if (full.items.len == 1) {
            try body.writer.print("0x{X:0>4}", .{full.items[0]});
        } else {
            for (full.items, 0..) |to, i| {
                try body.writer.print("{s}0x{X:0>4}", .{ if (i == 0) " " else ", ", to });
            }
            try body.writer.writeByte(' ');
        }
        try body.writer.writeAll("} },\n");
    }

    try w.print(
        \\/// The most characters any one character decomposes to.
        \\pub const max_decomposition_len = {d};
        \\
        \\/// Every character that HFS Plus stores decomposed, sorted by `cp`. All are in
        \\/// the Basic Multilingual Plane, and so are their decompositions. Hangul
        \\/// syllables are not listed, since their decomposition is arithmetic.
        \\pub const decompositions = [_]Decomposition{{
        \\
    , .{longest});
    try w.writeAll(body.written());
    try w.writeAll(
        \\};
        \\
        \\/// Every character of the Basic Multilingual Plane with a non-zero canonical
        \\/// combining class, sorted. HFS Plus gives all other characters class zero.
        \\pub const combining_classes = [_]CombiningClassRange{
        \\
    );
    for (classes.items) |r| {
        try w.print("    .{{ .first = 0x{X:0>4}, .last = 0x{X:0>4}, .class = {d} }},\n", .{ r.first, r.last, r.class });
    }
    try w.writeAll(
        \\};
        \\
        \\/// Every UTF-16 code unit that does not fold to itself, sorted by `from`.
        \\pub const case_folds = [_]CaseFold{
        \\
    );
    for (folds) |f| {
        try w.print("    .{{ .from = 0x{X:0>4}, .to = 0x{X:0>4} }},\n", .{ f.from, f.to });
    }
    try w.writeAll("};\n");
}

const usage =
    \\usage: gen-unicode tables <unicode-data> <case-folding> <output.zig>
    \\       gen-unicode trim-unicode-data <UnicodeData.txt> <output>
    \\       gen-unicode import-case-folding <FastUnicodeCompare.c> <output>
    \\
;

const max_input_size = 16 << 20;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    if (args.len < 2) return fail(io, "{s}", .{usage});
    const command = args[1];
    const paths = args[2..];

    var out: Writer.Allocating = .init(arena);
    if (std.mem.eql(u8, command, "tables") and paths.len == 3) {
        const unicode_data = try cwd.readFileAlloc(io, paths[0], arena, .limited(max_input_size));
        const case_folding = try cwd.readFileAlloc(io, paths[1], arena, .limited(max_input_size));
        try writeTables(arena, &out.writer, unicode_data, case_folding);
    } else if (std.mem.eql(u8, command, "trim-unicode-data") and paths.len == 2) {
        const unicode_data = try cwd.readFileAlloc(io, paths[0], arena, .limited(max_input_size));
        try writeTrimmedUnicodeData(arena, &out.writer, unicode_data);
    } else if (std.mem.eql(u8, command, "import-case-folding") and paths.len == 2) {
        const c_source = try cwd.readFileAlloc(io, paths[0], arena, .limited(max_input_size));
        try writeCaseFolding(arena, &out.writer, c_source);
    } else {
        return fail(io, "{s}", .{usage});
    }

    try cwd.writeFile(io, .{ .sub_path = paths[paths.len - 1], .data = out.written() });
    return 0;
}

fn fail(io: std.Io, comptime fmt: []const u8, args: anytype) u8 {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
    return 2;
}

const testing = std.testing;

fn generate(comptime function: anytype, inputs: anytype) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try @call(.auto, function, .{ arena_state.allocator(), &out.writer } ++ inputs);
    return out.toOwnedSlice();
}

test "the checked-in tables match what the generator produces" {
    const generated = try generate(writeTables, .{
        @as([]const u8, @embedFile("unicode/UnicodeData-3.2.0.trimmed.txt")),
        @as([]const u8, @embedFile("unicode/hfsplus-casefold.txt")),
    });
    defer testing.allocator.free(generated);
    // On failure, `zig build gen-unicode` rewrites src/unicode_tables.zig.
    try testing.expectEqualStrings(generated, @embedFile("checked_in_tables"));
}

test "trimming keeps combining marks and decompositions outside the excluded ranges" {
    const trimmed = try generate(writeTrimmedUnicodeData, .{@as([]const u8,
        \\0041;LATIN CAPITAL LETTER A;Lu;0;L;;;;;N;;;;0061;
        \\00C0;LATIN CAPITAL LETTER A WITH GRAVE;Lu;0;L;0041 0300;;;;N;LATIN CAPITAL LETTER A GRAVE;;;00E0;
        \\00A0;NO-BREAK SPACE;Zs;0;CS;<noBreak> 0020;;;;N;NON-BREAKING SPACE;;;;
        \\0300;COMBINING GRAVE ACCENT;Mn;230;NSM;;;;;N;NON-SPACING GRAVE;Varia;;;
        \\20D0;COMBINING LEFT HARPOON ABOVE;Mn;230;NSM;;;;;N;NON-SPACING LEFT HARPOON ABOVE;;;;
        \\212B;ANGSTROM SIGN;So;0;L;00C5;;;;N;ANGSTROM UNIT;;;00E5;
        \\F900;CJK COMPATIBILITY IDEOGRAPH-F900;Lo;0;L;8C48;;;;N;;;;;
        \\2F800;CJK COMPATIBILITY IDEOGRAPH-2F800;Lo;0;L;4E3D;;;;N;;;;;
        \\1D165;MUSICAL SYMBOL COMBINING STEM;Mc;216;L;;;;;N;;;;;
        \\
    )});
    defer testing.allocator.free(trimmed);

    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(testing.allocator);
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        try kept.appendSlice(testing.allocator, line[0..std.mem.findScalar(u8, line, ';').?]);
        try kept.append(testing.allocator, ' ');
    }
    try testing.expectEqualStrings("00C0 0300 20D0 ", kept.items);
    // Kept lines are copied whole.
    try testing.expect(std.mem.find(u8, trimmed, "\n0300;COMBINING GRAVE ACCENT;Mn;230;NSM;;;;;N;NON-SPACING GRAVE;Varia;;;\n") != null);
}

test "tables hold full decompositions, merged class ranges and the case folds" {
    const tables = try generate(writeTables, .{
        @as([]const u8,
            \\# comment
            \\00C5;LATIN CAPITAL LETTER A WITH RING ABOVE;Lu;0;L;0041 030A;;;;N;;;;00E5;
            \\01FA;LATIN CAPITAL LETTER A WITH RING ABOVE AND ACUTE;Lu;0;L;00C5 0301;;;;N;;;;01FB;
            \\0300;COMBINING GRAVE ACCENT;Mn;230;NSM;;;;;N;;;;;
            \\0301;COMBINING ACUTE ACCENT;Mn;230;NSM;;;;;N;;;;;
            \\0316;COMBINING GRAVE ACCENT BELOW;Mn;220;NSM;;;;;N;;;;;
            \\0340;COMBINING GRAVE TONE MARK;Mn;230;NSM;0300;;;;N;;;;;
            \\212B;ANGSTROM SIGN;So;0;L;00C5;;;;N;ANGSTROM UNIT;;;00E5;
            \\1D15E;MUSICAL SYMBOL HALF NOTE;So;0;L;1D157 1D165;;;;N;;;;;
            \\1D165;MUSICAL SYMBOL COMBINING STEM;Mc;216;L;;;;;N;;;;;
            \\
        ),
        @as([]const u8,
            \\# comment
            \\0000; FFFF
            \\0041; 0061
            \\200C; 0000
            \\
        ),
    });
    defer testing.allocator.free(tables);

    for ([_][]const u8{
        "pub const max_decomposition_len = 3;\n",
        "    .{ .cp = 0x00C5, .to = &.{ 0x0041, 0x030A } },\n",
        // Decomposed through U+00C5.
        "    .{ .cp = 0x01FA, .to = &.{ 0x0041, 0x030A, 0x0301 } },\n",
        "    .{ .cp = 0x0340, .to = &.{0x0300} },\n",
        "    .{ .first = 0x0300, .last = 0x0301, .class = 230 },\n",
        "    .{ .first = 0x0316, .last = 0x0316, .class = 220 },\n",
        "    .{ .first = 0x0340, .last = 0x0340, .class = 230 },\n",
        "    .{ .from = 0x0000, .to = 0xFFFF },\n",
        "    .{ .from = 0x0041, .to = 0x0061 },\n",
        "    .{ .from = 0x200C, .to = 0x0000 },\n",
    }) |expected| {
        try testing.expect(std.mem.find(u8, tables, expected) != null);
    }
    // U+212B and U+1D15E are in excluded ranges, so they have no entries.
    try testing.expect(std.mem.find(u8, tables, "0x212B") == null);
    try testing.expect(std.mem.find(u8, tables, "0x1D15E") == null);
    // U+1D165 is outside the BMP, so its combining class is left out.
    try testing.expect(std.mem.find(u8, tables, "0x1D165") == null);
}

test "a decomposition that refers to itself is rejected" {
    try testing.expectError(error.DecompositionCycle, generate(writeTables, .{
        @as([]const u8,
            \\00C5;A;Lu;0;L;00C6;;;;N;;;;;
            \\00C6;B;Lu;0;L;00C5;;;;N;;;;;
            \\
        ),
        @as([]const u8, ""),
    }));
}

test "malformed inputs are rejected" {
    const no_folds: []const u8 = "";
    try testing.expectError(error.BadUnicodeData, generate(writeTables, .{ @as([]const u8, "00C5;A;Lu\n"), no_folds }));
    try testing.expectError(error.BadUnicodeData, generate(writeTables, .{ @as([]const u8, "XYZ;A;Lu;0;L;;;;;N;;;;;\n"), no_folds }));
    const no_data: []const u8 = "";
    try testing.expectError(error.BadCaseFolding, generate(writeTables, .{ no_data, @as([]const u8, "0041 0061\n") }));
    // Out of order.
    try testing.expectError(error.BadCaseFolding, generate(writeTables, .{ no_data, @as([]const u8, "0042; 0062\n0041; 0061\n") }));
}

/// A `gLowerCaseTable` with one subtable, for high byte 0x00, in the layout
/// and with the line endings of the original file.
fn sampleLowerCaseTable(arena: Allocator) ![]const u8 {
    var w: Writer.Allocating = .init(arena);
    try w.writer.writeAll("// 0x1234 in a comment is not data\rUInt16 gLowerCaseTable[] = {\r    /* 0 */ 0x0100,");
    for (1..256) |_| try w.writer.writeAll(" 0x0000,");
    try w.writer.writeAll("\r    // Table 1 (for high byte 0x00)\r");
    for (0..256) |unit| {
        const folded: usize = switch (unit) {
            0 => 0xFFFF,
            'A'...'Z' => unit + 0x20,
            else => unit,
        };
        try w.writer.print(" 0x{X:0>4},", .{folded});
    }
    try w.writer.writeAll("\r};\r");
    return w.written();
}

test "the case folding file lists the code units of gLowerCaseTable that change" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const folding = try generate(writeCaseFolding, .{try sampleLowerCaseTable(arena_state.allocator())});
    defer testing.allocator.free(folding);

    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, folding, '\n');
    while (lines.next()) |line| {
        if (line.len != 0 and line[0] != '#') count += 1;
    }
    try testing.expectEqual(@as(usize, 27), count);
    try testing.expect(std.mem.find(u8, folding, "\n0000; FFFF\n0041; 0061\n") != null);
    try testing.expect(std.mem.endsWith(u8, folding, "\n005A; 007A\n"));
}

test "a truncated gLowerCaseTable is rejected" {
    try testing.expectError(error.BadLowerCaseTable, generate(writeCaseFolding, .{@as([]const u8, "UInt16 gLowerCaseTable[] = { 0x0100, 0x0000 };")}));
    try testing.expectError(error.BadLowerCaseTable, generate(writeCaseFolding, .{@as([]const u8, "int x;")}));
}
