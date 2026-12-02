// SPDX-License-Identifier: Apache-2.0

//! HFS+ file names: conversion to catalog-key UTF-16 and the catalog name
//! order.
//!
//! This file is an ASCII-only stub. The hfsplus-unicode branch replaces it
//! with the full TN1150 decomposition and case-folding tables, behind the
//! same two functions. Any non-ASCII byte is rejected with
//! `error.InvalidUtf8` until then.

const std = @import("std");

pub const NameError = error{ InvalidUtf8, NameTooLong, OutOfMemory };

/// The most UTF-16 code units an HFS+ name can hold (HFSUniStr255).
const max_name_units = 255;

/// UTF-8 name -> HFS+ catalog-key UTF-16 (NFD per TN1150, ':' stored for '/'). Caller frees.
///
/// A ':' in the POSIX name is stored as '/' on disk. macOS swaps the two
/// when it presents the catalog name as a POSIX path component.
pub fn hfsName(gpa: std.mem.Allocator, utf8: []const u8) NameError![]u16 {
    for (utf8) |byte| {
        if (byte >= 0x80) return error.InvalidUtf8;
    }
    if (utf8.len > max_name_units) return error.NameTooLong;
    const units = try gpa.alloc(u16, utf8.len);
    for (utf8, units) |byte, *unit| {
        unit.* = if (byte == ':') '/' else byte;
    }
    return units;
}

/// Case-insensitive HFS+ catalog name order (TN1150 FastUnicodeCompare).
pub fn compareNames(a: []const u16, b: []const u16) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        // Zero marks the end of a name. No ASCII character folds to zero,
        // so nothing is skipped here. The full tables fold ignorable
        // characters to zero.
        const c1: u16 = if (i < a.len) fold(a[i]) else 0;
        const c2: u16 = if (j < b.len) fold(b[j]) else 0;
        i += 1;
        j += 1;
        if (c1 != c2) return std.math.order(c1, c2);
        if (c1 == 0) return .eq;
    }
}

/// The ASCII rows of the TN1150 lower case table. NUL maps to 0xFFFF, so
/// that zero can mark the end of a name.
fn fold(unit: u16) u16 {
    return switch (unit) {
        0 => 0xffff,
        'A'...'Z' => unit + ('a' - 'A'),
        else => unit,
    };
}

const testing = std.testing;

fn expectOrder(expected: std.math.Order, a: []const u8, b: []const u8) !void {
    const ua = try hfsName(testing.allocator, a);
    defer testing.allocator.free(ua);
    const ub = try hfsName(testing.allocator, b);
    defer testing.allocator.free(ub);
    try testing.expectEqual(expected, compareNames(ua, ub));
}

test "hfsName widens ASCII to UTF-16" {
    const units = try hfsName(testing.allocator, "Info.plist");
    defer testing.allocator.free(units);
    try testing.expectEqualSlices(u16, &.{ 'I', 'n', 'f', 'o', '.', 'p', 'l', 'i', 's', 't' }, units);
}

test "hfsName stores a colon as a slash" {
    const units = try hfsName(testing.allocator, "a:b");
    defer testing.allocator.free(units);
    try testing.expectEqualSlices(u16, &.{ 'a', '/', 'b' }, units);
}

test "hfsName rejects non-ASCII bytes in the stub" {
    try testing.expectError(error.InvalidUtf8, hfsName(testing.allocator, "caf\xc3\xa9"));
}

test "hfsName rejects names longer than 255 units" {
    const long: [256]u8 = @splat('x');
    const ok = try hfsName(testing.allocator, long[0..255]);
    testing.allocator.free(ok);
    try testing.expectError(error.NameTooLong, hfsName(testing.allocator, &long));
}

test "compareNames ignores ASCII case" {
    try expectOrder(.eq, "README", "readme");
    try expectOrder(.lt, "alpha", "Beta");
    try expectOrder(.gt, "gamma", "Beta");
}

test "compareNames orders a prefix first and the empty name before all" {
    try expectOrder(.lt, "app", "apple");
    try expectOrder(.gt, "apple", "app");
    try expectOrder(.lt, "", "a");
    try expectOrder(.eq, "", "");
}

test "compareNames folds before comparing, so '_' sorts before letters" {
    // '_' (0x5f) lies between 'Z' (0x5a) and 'a' (0x61). After folding,
    // every letter compares above it.
    try expectOrder(.lt, "_", "Z");
    try expectOrder(.lt, "_", "a");
}
