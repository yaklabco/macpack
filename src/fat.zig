// SPDX-License-Identifier: Apache-2.0

//! Universal ("fat") Mach-O binaries: merge thin 64-bit slices into one
//! file, as `lipo -create` does.
//!
//! The layout follows `<mach-o/fat.h>`: a big-endian `fat_header`, one
//! `fat_arch` per slice, then each slice at an offset aligned to its
//! architecture's page size. Slices are ordered by alignment, smallest
//! first, which keeps padding to a minimum.

const std = @import("std");
const macho = std.macho;

pub const Error = error{
    /// No slices were given.
    NoSlices,
    /// More than `max_slices` slices were given.
    TooManySlices,
    /// A slice is not a little-endian 64-bit Mach-O file.
    NotThinMachO64,
    /// Two slices have the same CPU type and subtype.
    DuplicateArchitecture,
    /// The merged file would pass 4 GiB, which needs the fat64 format.
    TooLarge,
};

/// The most slices one universal binary can hold here. Real binaries have
/// two or three.
pub const max_slices = 8;

/// A thin slice, ready to place in a universal binary.
pub const Slice = struct {
    cputype: macho.cpu_type_t,
    cpusubtype: macho.cpu_subtype_t,
    /// log2 of the slice's alignment in the file.
    align_log2: u5,
    data: []const u8,
};

const cpu_arch_mask: u32 = 0xff000000; // CPU_ARCH_MASK and CPU_SUBTYPE_MASK
const cpu_type_arm: macho.cpu_type_t = 12;

/// Read the CPU type of a thin 64-bit Mach-O file.
pub fn inspect(data: []const u8) Error!Slice {
    if (data.len < @sizeOf(macho.mach_header_64)) return error.NotThinMachO64;
    if (std.mem.readInt(u32, data[0..4], .little) != macho.MH_MAGIC_64) return error.NotThinMachO64;
    const cputype = std.mem.readInt(macho.cpu_type_t, data[4..8], .little);
    const cpusubtype = std.mem.readInt(macho.cpu_subtype_t, data[8..12], .little);
    // ARM64 uses 16 KiB pages. Everything else here uses 4 KiB.
    const is_arm = (@as(u32, @bitCast(cputype)) & ~cpu_arch_mask) == cpu_type_arm;
    return .{
        .cputype = cputype,
        .cpusubtype = cpusubtype,
        .align_log2 = if (is_arm) 14 else 12,
        .data = data,
    };
}

/// Where each slice goes in the merged file.
pub const Layout = struct {
    slices: [max_slices]Slice,
    offsets: [max_slices]u32,
    len: usize,
    /// Total size of the merged file in bytes.
    size: u64,

    pub fn get(l: *const Layout) []const Slice {
        return l.slices[0..l.len];
    }
};

/// Check the slices and work out where each one goes.
pub fn plan(thin: []const []const u8) Error!Layout {
    if (thin.len == 0) return error.NoSlices;
    if (thin.len > max_slices) return error.TooManySlices;

    var layout: Layout = .{ .slices = undefined, .offsets = undefined, .len = thin.len, .size = 0 };
    for (thin, 0..) |data, i| {
        const s = try inspect(data);
        for (layout.slices[0..i]) |other| {
            if (other.cputype == s.cputype and sameSubtype(other.cpusubtype, s.cpusubtype)) {
                return error.DuplicateArchitecture;
            }
        }
        layout.slices[i] = s;
    }
    std.sort.insertion(Slice, layout.slices[0..thin.len], {}, lessAligned);

    var end: u64 = @sizeOf(macho.fat_header) + @sizeOf(macho.fat_arch) * thin.len;
    for (layout.slices[0..thin.len], 0..) |s, i| {
        const offset = std.mem.alignForward(u64, end, @as(u64, 1) << s.align_log2);
        end = offset + s.data.len;
        if (end > std.math.maxInt(u32)) return error.TooLarge;
        layout.offsets[i] = @intCast(offset);
    }
    layout.size = end;
    return layout;
}

/// Merge thin 64-bit Mach-O files into a universal binary written to `w`.
pub fn merge(w: *std.Io.Writer, thin: []const []const u8) (Error || std.Io.Writer.Error)!void {
    const layout = try plan(thin);
    const slices = layout.get();

    try w.writeInt(u32, macho.FAT_MAGIC, .big);
    try w.writeInt(u32, @intCast(slices.len), .big);
    for (slices, layout.offsets[0..slices.len]) |s, offset| {
        try w.writeInt(macho.cpu_type_t, s.cputype, .big);
        try w.writeInt(macho.cpu_subtype_t, s.cpusubtype, .big);
        try w.writeInt(u32, offset, .big);
        try w.writeInt(u32, @intCast(s.data.len), .big);
        try w.writeInt(u32, s.align_log2, .big);
    }

    var pos: u64 = @sizeOf(macho.fat_header) + @sizeOf(macho.fat_arch) * slices.len;
    for (slices, layout.offsets[0..slices.len]) |s, offset| {
        try w.splatByteAll(0, @intCast(offset - pos));
        try w.writeAll(s.data);
        pos = offset + s.data.len;
    }
}

/// Subtypes match when they differ only in capability bits, such as
/// CPU_SUBTYPE_LIB64.
fn sameSubtype(a: macho.cpu_subtype_t, b: macho.cpu_subtype_t) bool {
    return (@as(u32, @bitCast(a)) & ~cpu_arch_mask) == (@as(u32, @bitCast(b)) & ~cpu_arch_mask);
}

fn lessAligned(_: void, a: Slice, b: Slice) bool {
    return a.align_log2 < b.align_log2;
}

const testing = std.testing;

const cpu_subtype_x86_64_all: macho.cpu_subtype_t = 3;
const cpu_subtype_lib64: u32 = 0x80000000;

/// A fake thin Mach-O: a header followed by `fill` bytes of `byte`.
fn fakeSlice(buf: []u8, cputype: macho.cpu_type_t, cpusubtype: macho.cpu_subtype_t, byte: u8) []u8 {
    @memset(buf, byte);
    std.mem.writeInt(u32, buf[0..4], macho.MH_MAGIC_64, .little);
    std.mem.writeInt(macho.cpu_type_t, buf[4..8], cputype, .little);
    std.mem.writeInt(macho.cpu_subtype_t, buf[8..12], cpusubtype, .little);
    return buf;
}

fn mergeAlloc(thin: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try merge(&out.writer, thin);
    return out.toOwnedSlice();
}

fn readBe(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

test "merge puts the 4 KiB aligned slice first and aligns each slice" {
    var arm_buf: [100]u8 = undefined;
    var x86_buf: [5000]u8 = undefined;
    const arm = fakeSlice(&arm_buf, macho.CPU_TYPE_ARM64, 0, 0xaa);
    const x86 = fakeSlice(&x86_buf, macho.CPU_TYPE_X86_64, cpu_subtype_x86_64_all, 0xbb);

    const fat = try mergeAlloc(&.{ arm, x86 });
    defer testing.allocator.free(fat);

    try testing.expectEqual(macho.FAT_MAGIC, readBe(fat, 0));
    try testing.expectEqual(@as(u32, 2), readBe(fat, 4));

    // x86_64 first, at the first 4 KiB boundary.
    try testing.expectEqual(@as(u32, @bitCast(macho.CPU_TYPE_X86_64)), readBe(fat, 8));
    try testing.expectEqual(@as(u32, 3), readBe(fat, 12));
    try testing.expectEqual(@as(u32, 4096), readBe(fat, 16));
    try testing.expectEqual(@as(u32, 5000), readBe(fat, 20));
    try testing.expectEqual(@as(u32, 12), readBe(fat, 24));

    // arm64 next, at the first 16 KiB boundary after the x86_64 slice.
    try testing.expectEqual(@as(u32, @bitCast(macho.CPU_TYPE_ARM64)), readBe(fat, 28));
    try testing.expectEqual(@as(u32, 0), readBe(fat, 32));
    try testing.expectEqual(@as(u32, 16384), readBe(fat, 36));
    try testing.expectEqual(@as(u32, 100), readBe(fat, 40));
    try testing.expectEqual(@as(u32, 14), readBe(fat, 44));

    try testing.expectEqualSlices(u8, x86, fat[4096..][0..5000]);
    try testing.expectEqualSlices(u8, arm, fat[16384..][0..100]);
    try testing.expectEqual(@as(usize, 16384 + 100), fat.len);
}

test "padding between header and slices is zero" {
    var arm_buf: [64]u8 = undefined;
    const arm = fakeSlice(&arm_buf, macho.CPU_TYPE_ARM64, 0, 0xaa);
    const fat = try mergeAlloc(&.{arm});
    defer testing.allocator.free(fat);
    for (fat[28..16384]) |b| try testing.expectEqual(@as(u8, 0), b);
}

test "a single slice still makes a universal binary" {
    var x86_buf: [64]u8 = undefined;
    const x86 = fakeSlice(&x86_buf, macho.CPU_TYPE_X86_64, cpu_subtype_x86_64_all, 1);
    const fat = try mergeAlloc(&.{x86});
    defer testing.allocator.free(fat);
    try testing.expectEqual(@as(u32, 1), readBe(fat, 4));
    try testing.expectEqual(@as(usize, 4096 + 64), fat.len);
}

test "plan reports the merged size without writing" {
    var arm_buf: [100]u8 = undefined;
    var x86_buf: [5000]u8 = undefined;
    const layout = try plan(&.{
        fakeSlice(&arm_buf, macho.CPU_TYPE_ARM64, 0, 0),
        fakeSlice(&x86_buf, macho.CPU_TYPE_X86_64, cpu_subtype_x86_64_all, 0),
    });
    try testing.expectEqual(@as(u64, 16384 + 100), layout.size);
    try testing.expectEqual(@as(usize, 2), layout.get().len);
}

test "the capability bit in the subtype is kept" {
    var x86_buf: [64]u8 = undefined;
    const subtype: macho.cpu_subtype_t = @bitCast(cpu_subtype_lib64 | 3);
    const fat = try mergeAlloc(&.{fakeSlice(&x86_buf, macho.CPU_TYPE_X86_64, subtype, 0)});
    defer testing.allocator.free(fat);
    try testing.expectEqual(cpu_subtype_lib64 | 3, readBe(fat, 12));
}

test "rejects no slices" {
    try testing.expectError(error.NoSlices, plan(&.{}));
}

test "rejects more than max_slices" {
    var bufs: [max_slices + 1][64]u8 = undefined;
    var thin: [max_slices + 1][]const u8 = undefined;
    for (&bufs, &thin, 0..) |*b, *t, i| t.* = fakeSlice(b, macho.CPU_TYPE_X86_64, @intCast(i), 0);
    try testing.expectError(error.TooManySlices, plan(&thin));
}

test "rejects files that are not thin 64-bit Mach-O" {
    var buf: [64]u8 = undefined;
    @memset(&buf, 0);
    try testing.expectError(error.NotThinMachO64, plan(&.{&buf}));

    // Too short to hold a header.
    try testing.expectError(error.NotThinMachO64, plan(&.{buf[0..8]}));

    // 32-bit Mach-O.
    std.mem.writeInt(u32, buf[0..4], macho.MH_MAGIC, .little);
    try testing.expectError(error.NotThinMachO64, plan(&.{&buf}));

    // Big-endian 64-bit Mach-O.
    std.mem.writeInt(u32, buf[0..4], macho.MH_MAGIC_64, .big);
    try testing.expectError(error.NotThinMachO64, plan(&.{&buf}));

    // Already a universal binary.
    std.mem.writeInt(u32, buf[0..4], macho.FAT_MAGIC, .big);
    try testing.expectError(error.NotThinMachO64, plan(&.{&buf}));
}

test "rejects two slices for the same architecture" {
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    try testing.expectError(error.DuplicateArchitecture, plan(&.{
        fakeSlice(&a, macho.CPU_TYPE_ARM64, 0, 0),
        fakeSlice(&b, macho.CPU_TYPE_ARM64, 0, 1),
    }));
}

test "subtypes that differ only in capability bits are duplicates" {
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    try testing.expectError(error.DuplicateArchitecture, plan(&.{
        fakeSlice(&a, macho.CPU_TYPE_X86_64, cpu_subtype_x86_64_all, 0),
        fakeSlice(&b, macho.CPU_TYPE_X86_64, @bitCast(cpu_subtype_lib64 | 3), 0),
    }));
}

test "arm64e is a separate architecture from arm64" {
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    const layout = try plan(&.{
        fakeSlice(&a, macho.CPU_TYPE_ARM64, 0, 0),
        fakeSlice(&b, macho.CPU_TYPE_ARM64, 2, 0), // CPU_SUBTYPE_ARM64E
    });
    try testing.expectEqual(@as(u5, 14), layout.get()[1].align_log2);
}
