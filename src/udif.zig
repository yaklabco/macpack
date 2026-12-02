// SPDX-License-Identifier: Apache-2.0

//! UDIF disk images in the UDZO (zlib-compressed) format: wrap a raw disk
//! volume in the container that `hdiutil` reads as a `.dmg`.
//!
//! The file has three parts, in order:
//!
//! 1. The data fork: the volume cut into chunks of `Options.chunk_sectors`
//!    512-byte sectors, each compressed with zlib. All-zero chunks take no
//!    space. They are recorded as zero-fill runs.
//! 2. An XML property list. Its `resource-fork` dictionary holds a `blkx`
//!    array with one entry for the volume. The entry's `Data` is a `mish`
//!    block table, base64 encoded, that maps each chunk to its sectors.
//! 3. A 512-byte big-endian `koly` trailer that locates the data fork and
//!    the property list and carries CRC-32 checksums.
//!
//! The image has no partition map: its one `blkx` entry covers the whole
//! volume, as `hdiutil create -layout NONE` makes. Output is deterministic:
//! nothing depends on the time or on random numbers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;

pub const sector_size = 512;

pub const Error = error{
    /// The volume is empty.
    EmptyVolume,
    /// The volume's length is not a multiple of 512 bytes.
    NotSectorAligned,
    /// `Options.chunk_sectors` is zero.
    InvalidChunkSize,
};

pub const Options = struct {
    /// Sectors of input per compressed chunk. 2048 sectors is 1 MiB.
    chunk_sectors: u32 = 2048,
    /// zlib effort. Higher levels make smaller images and take longer.
    compression: flate.Compress.Options = .best,
    /// The name `hdiutil` shows for the volume's partition.
    partition_name: []const u8 = "whole disk (Apple_HFS : 0)",
};

/// How a chunk's sectors are stored in the data fork.
pub const ChunkType = enum(u32) {
    /// Sectors read as zeros and take no space.
    zero_fill = 0x00000000,
    /// Sectors are stored as is.
    raw = 0x00000001,
    /// Sectors are unused and read as zeros.
    ignore = 0x00000002,
    /// Sectors are stored as a zlib stream.
    zlib = 0x80000005,
    /// A comment. Covers no sectors.
    comment = 0x7ffffffe,
    /// Ends the block table.
    terminator = 0xffffffff,
    _,
};

/// One entry of a `mish` block table.
pub const Chunk = struct {
    type: ChunkType,
    comment: u32 = 0,
    /// First sector, relative to the start of the block table's range.
    sector: u64,
    sector_count: u64,
    /// Where the stored bytes start in the data fork.
    offset: u64,
    /// How many bytes are stored.
    length: u64,
};

const koly_size = 512;
const mish_header_size = 204;
const chunk_entry_size = 40;
const checksum_type_crc32 = 2;
/// The flag hdiutil sets on single-file images.
const koly_flag_flattened = 1;
/// The image variant hdiutil writes for a device image.
const image_variant_device = 1;
/// The `blkx` entry ID and `mish` block descriptor of a volume with no
/// partition map.
const whole_disk_id: i32 = -1;

/// Check that `write` would accept `volume` and `options`, without writing.
pub fn validate(volume: []const u8, options: Options) Error!void {
    if (volume.len == 0) return error.EmptyVolume;
    if (volume.len % sector_size != 0) return error.NotSectorAligned;
    if (options.chunk_sectors == 0) return error.InvalidChunkSize;
}

/// Write `volume` as a UDZO image to `w`. `volume` holds whole sectors.
pub fn write(
    gpa: Allocator,
    w: *Writer,
    volume: []const u8,
    options: Options,
) (Error || Allocator.Error || Writer.Error)!void {
    try validate(volume, options);

    const sector_count: u64 = volume.len / sector_size;
    const chunk_bytes: usize = @as(usize, options.chunk_sectors) * sector_size;
    const chunk_count = std.math.divCeil(usize, volume.len, chunk_bytes) catch unreachable;

    const chunks = try gpa.alloc(Chunk, chunk_count + 1);
    defer gpa.free(chunks);

    var fork: ForkWriter = .{ .out = w };

    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const compressor = try gpa.create(flate.Compress);
    defer gpa.destroy(compressor);
    // Room for the worst case: a stored block per 64 KiB plus zlib framing.
    var packed_buf: Writer.Allocating = try .initCapacity(gpa, chunk_bytes + chunk_bytes / 1024 + 64);
    defer packed_buf.deinit();

    var volume_crc: Crc32 = .init();
    for (chunks[0..chunk_count], 0..) |*chunk, i| {
        const start = i * chunk_bytes;
        const data = volume[start..@min(start + chunk_bytes, volume.len)];
        volume_crc.update(data);
        chunk.* = .{
            .type = .zero_fill,
            .sector = start / sector_size,
            .sector_count = data.len / sector_size,
            .offset = fork.len,
            .length = 0,
        };
        if (std.mem.allEqual(u8, data, 0)) continue;

        packed_buf.clearRetainingCapacity();
        compressor.* = try .init(&packed_buf.writer, window, .zlib, options.compression);
        // A write into memory fails only when it cannot allocate. The same
        // holds for the block table and the property list below.
        compressor.writer.writeAll(data) catch return error.OutOfMemory;
        compressor.finish() catch return error.OutOfMemory;
        const zipped = packed_buf.written();

        // Keep incompressible chunks as they are.
        const stored, chunk.type = if (zipped.len < data.len) .{ zipped, .zlib } else .{ data, .raw };
        try fork.writeAll(stored);
        chunk.length = stored.len;
    }
    chunks[chunk_count] = .{
        .type = .terminator,
        .sector = sector_count,
        .sector_count = 0,
        .offset = fork.len,
        .length = 0,
    };

    const blkx_crc = volume_crc.final();
    var mish_buf: Writer.Allocating = try .initCapacity(gpa, mish_header_size + chunks.len * chunk_entry_size);
    defer mish_buf.deinit();
    writeMish(&mish_buf.writer, .{
        .sector_count = sector_count,
        .buffers_needed = options.chunk_sectors + 8,
        .block_descriptors = @bitCast(whole_disk_id),
        .checksum = blkx_crc,
    }, chunks) catch return error.OutOfMemory;

    var xml: Writer.Allocating = .init(gpa);
    defer xml.deinit();
    writePlist(&xml.writer, &.{.{
        .name = options.partition_name,
        .id = whole_disk_id,
        .mish = mish_buf.written(),
    }}) catch return error.OutOfMemory;
    try w.writeAll(xml.written());

    try writeKoly(w, .{
        .data_fork_length = fork.len,
        .xml_offset = fork.len,
        .xml_length = xml.written().len,
        .data_checksum = fork.crc.final(),
        .master_checksum = masterChecksum(&.{blkx_crc}),
        .sector_count = sector_count,
    });
}

/// Passes data fork bytes through to the output and keeps their length and
/// CRC-32.
const ForkWriter = struct {
    out: *Writer,
    len: u64 = 0,
    crc: Crc32 = .init(),

    fn writeAll(f: *ForkWriter, bytes: []const u8) Writer.Error!void {
        try f.out.writeAll(bytes);
        f.len += bytes.len;
        f.crc.update(bytes);
    }
};

/// The trailer's master checksum: the CRC-32 of every `blkx` table's
/// CRC-32, each as 4 big-endian bytes, in table order.
fn masterChecksum(table_crcs: []const u32) u32 {
    var crc: Crc32 = .init();
    for (table_crcs) |c| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, c, .big);
        crc.update(&bytes);
    }
    return crc.final();
}

/// The fields of a `koly` trailer that vary between images.
const Koly = struct {
    data_fork_length: u64,
    xml_offset: u64,
    xml_length: u64,
    data_checksum: u32,
    master_checksum: u32,
    sector_count: u64,
};

/// Write the 512-byte trailer. Every field is big-endian.
fn writeKoly(w: *Writer, k: Koly) Writer.Error!void {
    try w.writeAll("koly");
    try w.writeInt(u32, 4, .big); // version
    try w.writeInt(u32, koly_size, .big); // header size
    try w.writeInt(u32, koly_flag_flattened, .big);
    try w.writeInt(u64, 0, .big); // running data fork offset
    try w.writeInt(u64, 0, .big); // data fork offset
    try w.writeInt(u64, k.data_fork_length, .big);
    try w.writeInt(u64, 0, .big); // resource fork offset
    try w.writeInt(u64, 0, .big); // resource fork length
    // Segment number, count and ID. hdiutil leaves them zero in a
    // single-file image.
    try w.splatByteAll(0, 24);
    try writeChecksum(w, k.data_checksum);
    try w.writeInt(u64, k.xml_offset, .big);
    try w.writeInt(u64, k.xml_length, .big);
    try w.splatByteAll(0, 120); // reserved
    try writeChecksum(w, k.master_checksum);
    try w.writeInt(u32, image_variant_device, .big);
    try w.writeInt(u64, k.sector_count, .big);
    try w.splatByteAll(0, 12); // reserved
}

/// A checksum record: type, size in bits, then 32 words of which a CRC-32
/// uses the first.
fn writeChecksum(w: *Writer, crc: u32) Writer.Error!void {
    try w.writeInt(u32, checksum_type_crc32, .big);
    try w.writeInt(u32, 32, .big);
    try w.writeInt(u32, crc, .big);
    try w.splatByteAll(0, 31 * 4);
}

const MishHeader = struct {
    /// First sector the table covers. Zero without a partition map.
    sector: u64 = 0,
    sector_count: u64,
    /// Sectors of buffer a reader needs to expand the largest chunk.
    buffers_needed: u32,
    block_descriptors: u32,
    /// CRC-32 of the table's uncompressed sectors.
    checksum: u32,
};

/// Write a `mish` block table: a 204-byte header, then 40 bytes per chunk.
fn writeMish(w: *Writer, h: MishHeader, chunks: []const Chunk) Writer.Error!void {
    try w.writeAll("mish");
    try w.writeInt(u32, 1, .big); // version
    try w.writeInt(u64, h.sector, .big);
    try w.writeInt(u64, h.sector_count, .big);
    try w.writeInt(u64, 0, .big); // data offset
    try w.writeInt(u32, h.buffers_needed, .big);
    try w.writeInt(u32, h.block_descriptors, .big);
    try w.splatByteAll(0, 24); // reserved
    try writeChecksum(w, h.checksum);
    try w.writeInt(u32, @intCast(chunks.len), .big);
    for (chunks) |c| {
        try w.writeInt(u32, @backingInt(c.type), .big);
        try w.writeInt(u32, c.comment, .big);
        try w.writeInt(u64, c.sector, .big);
        try w.writeInt(u64, c.sector_count, .big);
        try w.writeInt(u64, c.offset, .big);
        try w.writeInt(u64, c.length, .big);
    }
}

const BlkxEntry = struct {
    name: []const u8,
    id: i32,
    mish: []const u8,
};

/// Base64 characters per line in `<data>` elements.
const base64_line = 52;

/// Write the XML property list that holds the `blkx` entries. Nesting is
/// shown with tabs, as Core Foundation writes it.
fn writePlist(w: *Writer, entries: []const BlkxEntry) Writer.Error!void {
    try w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\
    );
    try w.writeAll("\t<key>resource-fork</key>\n");
    try w.writeAll("\t<dict>\n");
    try w.writeAll("\t\t<key>blkx</key>\n");
    try w.writeAll("\t\t<array>\n");
    for (entries) |e| {
        try w.writeAll("\t\t\t<dict>\n");
        try w.writeAll("\t\t\t\t<key>Attributes</key>\n");
        try w.writeAll("\t\t\t\t<string>0x0050</string>\n");
        try w.writeAll("\t\t\t\t<key>CFName</key>\n");
        try writeStringElement(w, e.name);
        try w.writeAll("\t\t\t\t<key>Data</key>\n");
        try w.writeAll("\t\t\t\t<data>\n");
        try writeBase64Lines(w, e.mish, "\t\t\t\t");
        try w.writeAll("\t\t\t\t</data>\n");
        try w.writeAll("\t\t\t\t<key>ID</key>\n");
        try w.print("\t\t\t\t<string>{d}</string>\n", .{e.id});
        try w.writeAll("\t\t\t\t<key>Name</key>\n");
        try writeStringElement(w, e.name);
        try w.writeAll("\t\t\t</dict>\n");
    }
    try w.writeAll("\t\t</array>\n");
    try w.writeAll("\t</dict>\n");
    try w.writeAll(
        \\</dict>
        \\</plist>
        \\
    );
}

fn writeStringElement(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeAll("\t\t\t\t<string>");
    try writeEscaped(w, s);
    try w.writeAll("</string>\n");
}

fn writeBase64Lines(w: *Writer, bytes: []const u8, indent: []const u8) Writer.Error!void {
    const enc = std.base64.standard.Encoder;
    // 39 input bytes make one 52-character line.
    const per_line = base64_line / 4 * 3;
    var rest = bytes;
    var line: [base64_line]u8 = undefined;
    while (rest.len > 0) {
        const n = @min(rest.len, per_line);
        try w.writeAll(indent);
        try w.writeAll(enc.encode(&line, rest[0..n]));
        try w.writeByte('\n');
        rest = rest[n..];
    }
}

fn writeEscaped(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(c),
    };
}

/// Internal: a minimal UDIF reader for tests and the `check-udif` tool. It
/// reads what `write` makes and simple `hdiutil` images. It is not part of
/// the supported API and may change without notice.
pub const internal = struct {
    pub const ReadError = error{
        /// The input does not end with a valid `koly` trailer.
        BadTrailer,
        /// The property list or a block table is malformed.
        BadPlist,
        BadBlockTable,
        /// A chunk uses a compression this reader does not support.
        UnsupportedChunk,
        /// A chunk or table checksum does not match its data.
        ChecksumMismatch,
    };

    pub const Trailer = struct {
        version: u32,
        flags: u32,
        data_fork_offset: u64,
        data_fork_length: u64,
        rsrc_fork_offset: u64,
        rsrc_fork_length: u64,
        segment_number: u32,
        segment_count: u32,
        segment_id: [16]u8,
        data_checksum_type: u32,
        data_checksum: u32,
        xml_offset: u64,
        xml_length: u64,
        master_checksum_type: u32,
        master_checksum: u32,
        image_variant: u32,
        sector_count: u64,
    };

    pub fn parseTrailer(image: []const u8) ReadError!Trailer {
        if (image.len < koly_size) return error.BadTrailer;
        const k = image[image.len - koly_size ..];
        if (!std.mem.eql(u8, k[0..4], "koly")) return error.BadTrailer;
        if (be(u32, k, 8) != koly_size) return error.BadTrailer;
        return .{
            .version = be(u32, k, 4),
            .flags = be(u32, k, 12),
            .data_fork_offset = be(u64, k, 24),
            .data_fork_length = be(u64, k, 32),
            .rsrc_fork_offset = be(u64, k, 40),
            .rsrc_fork_length = be(u64, k, 48),
            .segment_number = be(u32, k, 56),
            .segment_count = be(u32, k, 60),
            .segment_id = k[64..80].*,
            .data_checksum_type = be(u32, k, 80),
            .data_checksum = be(u32, k, 88),
            .xml_offset = be(u64, k, 216),
            .xml_length = be(u64, k, 224),
            .master_checksum_type = be(u32, k, 352),
            .master_checksum = be(u32, k, 360),
            .image_variant = be(u32, k, 488),
            .sector_count = be(u64, k, 492),
        };
    }

    pub const Entry = struct {
        attributes: []const u8,
        cf_name: []const u8,
        name: []const u8,
        id: []const u8,
        /// Decoded `Data`, owned by the caller.
        data: []u8,
    };

    /// Read the entries of `resource-fork` key `kind`, such as "blkx" or
    /// "plst". Free with `freeEntries`.
    pub fn parseEntries(gpa: Allocator, xml: []const u8, kind: []const u8) (ReadError || Allocator.Error)![]Entry {
        var entries: std.ArrayList(Entry) = .empty;
        errdefer freeEntries(gpa, entries.items);

        var key_buf: [64]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "<key>{s}</key>", .{kind}) catch return error.BadPlist;
        const at = std.mem.indexOf(u8, xml, key) orelse return gpa.alloc(Entry, 0);
        var rest = xml[at + key.len ..];
        const array_start = std.mem.indexOf(u8, rest, "<array>") orelse return error.BadPlist;
        const array_end = std.mem.indexOf(u8, rest, "</array>") orelse return error.BadPlist;
        rest = rest[array_start..array_end];

        while (std.mem.indexOf(u8, rest, "<dict>")) |ds| {
            const de = std.mem.indexOfPos(u8, rest, ds, "</dict>") orelse return error.BadPlist;
            const dict = rest[ds..de];
            rest = rest[de..];
            const data_text = valueOf(dict, "Data", "data") orelse return error.BadPlist;
            const data = try decodeBase64(gpa, data_text);
            errdefer gpa.free(data);
            try entries.append(gpa, .{
                .attributes = valueOf(dict, "Attributes", "string") orelse "",
                .cf_name = valueOf(dict, "CFName", "string") orelse "",
                .name = valueOf(dict, "Name", "string") orelse "",
                .id = valueOf(dict, "ID", "string") orelse "",
                .data = data,
            });
        }
        return entries.toOwnedSlice(gpa);
    }

    fn decodeBase64(gpa: Allocator, text: []const u8) (ReadError || Allocator.Error)![]u8 {
        const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
        const buf = try gpa.alloc(u8, decoder.calcSizeUpperBound(text.len));
        errdefer gpa.free(buf);
        const n = decoder.decode(buf, text) catch return error.BadPlist;
        return gpa.realloc(buf, n);
    }

    pub fn freeEntries(gpa: Allocator, entries: []Entry) void {
        for (entries) |e| gpa.free(e.data);
        gpa.free(entries);
    }

    /// The text of the `<tag>` element after `<key>name</key>` in `dict`.
    fn valueOf(dict: []const u8, name: []const u8, comptime tag: []const u8) ?[]const u8 {
        var key_buf: [64]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "<key>{s}</key>", .{name}) catch return null;
        const k = std.mem.indexOf(u8, dict, key) orelse return null;
        const after = std.mem.trimStart(u8, dict[k + key.len ..], " \t\r\n");
        const open = "<" ++ tag ++ ">";
        if (std.mem.startsWith(u8, after, "<" ++ tag ++ "/>")) return "";
        if (!std.mem.startsWith(u8, after, open)) return null;
        const end = std.mem.indexOf(u8, after, "</" ++ tag ++ ">") orelse return null;
        return after[open.len..end];
    }

    pub const BlockTable = struct {
        sector: u64,
        sector_count: u64,
        data_offset: u64,
        buffers_needed: u32,
        block_descriptors: u32,
        checksum_type: u32,
        checksum: u32,
        /// Owned by the caller.
        chunks: []Chunk,
    };

    pub fn parseBlockTable(gpa: Allocator, m: []const u8) (ReadError || Allocator.Error)!BlockTable {
        if (m.len < mish_header_size or !std.mem.eql(u8, m[0..4], "mish")) return error.BadBlockTable;
        const n = be(u32, m, 200);
        if (m.len < mish_header_size + @as(usize, n) * chunk_entry_size) return error.BadBlockTable;
        const chunks = try gpa.alloc(Chunk, n);
        for (chunks, 0..) |*c, i| {
            const e = m[mish_header_size + i * chunk_entry_size ..];
            c.* = .{
                .type = @fromBackingInt(@intCast(be(u32, e, 0))),
                .comment = be(u32, e, 4),
                .sector = be(u64, e, 8),
                .sector_count = be(u64, e, 16),
                .offset = be(u64, e, 24),
                .length = be(u64, e, 32),
            };
        }
        return .{
            .sector = be(u64, m, 8),
            .sector_count = be(u64, m, 16),
            .data_offset = be(u64, m, 24),
            .buffers_needed = be(u32, m, 32),
            .block_descriptors = be(u32, m, 36),
            .checksum_type = be(u32, m, 64),
            .checksum = be(u32, m, 72),
            .chunks = chunks,
        };
    }

    /// Expand a whole image to its raw sectors, checking every checksum.
    /// The caller owns the result.
    pub fn extract(gpa: Allocator, image: []const u8) (ReadError || Allocator.Error)![]u8 {
        const t = try parseTrailer(image);
        if (t.xml_offset + t.xml_length > image.len - koly_size) return error.BadTrailer;
        if (t.data_fork_offset + t.data_fork_length > image.len - koly_size) return error.BadTrailer;
        const fork = image[t.data_fork_offset..][0..t.data_fork_length];
        if (t.data_checksum_type == checksum_type_crc32 and Crc32.hash(fork) != t.data_checksum)
            return error.ChecksumMismatch;

        const entries = try parseEntries(gpa, image[t.xml_offset..][0..t.xml_length], "blkx");
        defer freeEntries(gpa, entries);

        const out = try gpa.alloc(u8, t.sector_count * sector_size);
        errdefer gpa.free(out);
        @memset(out, 0);

        const table_crcs = try gpa.alloc(u32, entries.len);
        defer gpa.free(table_crcs);
        const window = try gpa.alloc(u8, flate.max_window_len);
        defer gpa.free(window);
        for (entries, table_crcs) |e, *table_crc| {
            const table = try parseBlockTable(gpa, e.data);
            defer gpa.free(table.chunks);
            const base = table.sector * sector_size;
            if (base + table.sector_count * sector_size > out.len) return error.BadBlockTable;
            // A table's checksum covers its sectors in order, leaving out
            // ignored ones: hdiutil gives a table of free space checksum 0.
            var crc: Crc32 = .init();
            for (table.chunks) |c| {
                if (c.type == .terminator) break;
                if (c.type == .comment) continue;
                const dst_start = base + c.sector * sector_size;
                const dst_len = c.sector_count * sector_size;
                if (dst_start + dst_len > out.len) return error.BadBlockTable;
                const dst = out[dst_start..][0..dst_len];
                const src_start = t.data_fork_offset + table.data_offset + c.offset;
                if (src_start + c.length > t.data_fork_offset + t.data_fork_length) return error.BadBlockTable;
                const src = image[src_start..][0..c.length];
                switch (c.type) {
                    .zero_fill, .ignore => {},
                    .raw => {
                        if (src.len != dst.len) return error.BadBlockTable;
                        @memcpy(dst, src);
                    },
                    .zlib => {
                        var in: std.Io.Reader = .fixed(src);
                        var z: flate.Decompress = .init(&in, .zlib, window);
                        z.reader.readSliceAll(dst) catch return error.BadBlockTable;
                    },
                    else => return error.UnsupportedChunk,
                }
                if (c.type != .ignore) crc.update(dst);
            }
            if (table.checksum_type == checksum_type_crc32 and crc.final() != table.checksum)
                return error.ChecksumMismatch;
            table_crc.* = table.checksum;
        }
        if (t.master_checksum_type == checksum_type_crc32 and masterChecksum(table_crcs) != t.master_checksum)
            return error.ChecksumMismatch;
        return out;
    }

    fn be(comptime T: type, bytes: []const u8, offset: usize) T {
        return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .big);
    }
};

const testing = std.testing;

const zero_sector: [sector_size]u8 = @splat(0);

fn writeAlloc(volume: []const u8, options: Options) ![]u8 {
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try write(testing.allocator, &out.writer, volume, options);
    return out.toOwnedSlice();
}

/// Deterministic bytes that zlib can shrink a little but not to nothing.
fn fillPattern(buf: []u8, seed: u64) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    for (buf) |*b| b.* = r.intRangeAtMost(u8, 'a', 'p');
}

fn expectRoundTrip(volume: []const u8, options: Options) !void {
    const image = try writeAlloc(volume, options);
    defer testing.allocator.free(image);
    const back = try internal.extract(testing.allocator, image);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, volume, back);
}

test "koly trailer layout" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeKoly(&out.writer, .{
        .data_fork_length = 0x1122,
        .xml_offset = 0x1122,
        .xml_length = 0x3344,
        .data_checksum = 0xdeadbeef,
        .master_checksum = 0xcafef00d,
        .sector_count = 0x5566,
    });
    const k = out.written();

    var want: [512]u8 = @splat(0);
    want[0..16].* = "koly\x00\x00\x00\x04\x00\x00\x02\x00\x00\x00\x00\x01".*;
    want[32..40].* = "\x00\x00\x00\x00\x00\x00\x11\x22".*; // data fork length
    // Segment number, count and ID stay zero, as hdiutil leaves them.
    want[80..92].* = "\x00\x00\x00\x02\x00\x00\x00\x20\xde\xad\xbe\xef".*;
    want[216..232].* = "\x00\x00\x00\x00\x00\x00\x11\x22\x00\x00\x00\x00\x00\x00\x33\x44".*;
    want[352..364].* = "\x00\x00\x00\x02\x00\x00\x00\x20\xca\xfe\xf0\x0d".*;
    want[488..500].* = "\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x55\x66".*;
    try testing.expectEqualSlices(u8, &want, k);
}

test "mish block table layout" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeMish(&out.writer, .{
        .sector_count = 0x0a00,
        .buffers_needed = 0x0808,
        .block_descriptors = 0xffffffff,
        .checksum = 0x01020304,
    }, &.{
        .{ .type = .zlib, .sector = 0, .sector_count = 0x0800, .offset = 0, .length = 0x99 },
        .{ .type = .zero_fill, .sector = 0x0800, .sector_count = 0x0200, .offset = 0x99, .length = 0 },
        .{ .type = .terminator, .sector = 0x0a00, .sector_count = 0, .offset = 0x99, .length = 0 },
    });
    const m = out.written();

    var want: [204 + 3 * 40]u8 = @splat(0);
    want[0..8].* = "mish\x00\x00\x00\x01".*;
    want[16..24].* = "\x00\x00\x00\x00\x00\x00\x0a\x00".*; // sector count
    want[32..40].* = "\x00\x00\x08\x08\xff\xff\xff\xff".*; // buffers, descriptors
    want[64..76].* = "\x00\x00\x00\x02\x00\x00\x00\x20\x01\x02\x03\x04".*;
    want[200..204].* = "\x00\x00\x00\x03".*;
    // zlib chunk
    want[204..208].* = "\x80\x00\x00\x05".*;
    want[220..228].* = "\x00\x00\x00\x00\x00\x00\x08\x00".*; // sector count
    want[236..244].* = "\x00\x00\x00\x00\x00\x00\x00\x99".*; // length
    // zero-fill chunk
    want[252..260].* = "\x00\x00\x00\x00\x00\x00\x08\x00".*;
    want[260..268].* = "\x00\x00\x00\x00\x00\x00\x02\x00".*;
    want[268..276].* = "\x00\x00\x00\x00\x00\x00\x00\x99".*;
    // terminator
    want[284..288].* = "\xff\xff\xff\xff".*;
    want[292..300].* = "\x00\x00\x00\x00\x00\x00\x0a\x00".*;
    want[308..316].* = "\x00\x00\x00\x00\x00\x00\x00\x99".*;
    try testing.expectEqualSlices(u8, &want, m);
}

test "property list holds one blkx entry" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writePlist(&out.writer, &.{.{ .name = "a & <b>", .id = -1, .mish = "mish" }});
    try testing.expectEqualStrings(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
            "<plist version=\"1.0\">\n" ++
            "<dict>\n" ++
            "\t<key>resource-fork</key>\n" ++
            "\t<dict>\n" ++
            "\t\t<key>blkx</key>\n" ++
            "\t\t<array>\n" ++
            "\t\t\t<dict>\n" ++
            "\t\t\t\t<key>Attributes</key>\n" ++
            "\t\t\t\t<string>0x0050</string>\n" ++
            "\t\t\t\t<key>CFName</key>\n" ++
            "\t\t\t\t<string>a &amp; &lt;b&gt;</string>\n" ++
            "\t\t\t\t<key>Data</key>\n" ++
            "\t\t\t\t<data>\n" ++
            "\t\t\t\tbWlzaA==\n" ++
            "\t\t\t\t</data>\n" ++
            "\t\t\t\t<key>ID</key>\n" ++
            "\t\t\t\t<string>-1</string>\n" ++
            "\t\t\t\t<key>Name</key>\n" ++
            "\t\t\t\t<string>a &amp; &lt;b&gt;</string>\n" ++
            "\t\t\t</dict>\n" ++
            "\t\t</array>\n" ++
            "\t</dict>\n" ++
            "</dict>\n" ++
            "</plist>\n",
        out.written(),
    );
}

test "base64 data wraps at 52 characters" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeBase64Lines(&out.writer, &@as([40]u8, @splat(0)), "\t");
    try testing.expectEqualStrings("\tAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n\tAA==\n", out.written());
}

test "one zero sector: checksums and an empty data fork" {
    const image = try writeAlloc(&zero_sector, .{});
    defer testing.allocator.free(image);
    const t = try internal.parseTrailer(image);
    try testing.expectEqual(@as(u64, 0), t.data_fork_length);
    try testing.expectEqual(@as(u64, 0), t.xml_offset);
    try testing.expectEqual(image.len - 512, t.xml_length);
    try testing.expectEqual(@as(u64, 1), t.sector_count);
    // CRC-32 of nothing, of 512 zero bytes and of that CRC's 4 big-endian
    // bytes, all computed with gzip.
    try testing.expectEqual(@as(u32, 0), t.data_checksum);
    try testing.expectEqual(@as(u32, 0x4e46f506), t.master_checksum);

    const entries = try internal.parseEntries(testing.allocator, image[0 .. image.len - 512], "blkx");
    defer internal.freeEntries(testing.allocator, entries);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings("-1", entries[0].id);
    try testing.expectEqualStrings("whole disk (Apple_HFS : 0)", entries[0].name);
    const table = try internal.parseBlockTable(testing.allocator, entries[0].data);
    defer testing.allocator.free(table.chunks);
    try testing.expectEqual(@as(u32, 0xb2aa7578), table.checksum);
    try testing.expectEqual(@as(u32, 0xffffffff), table.block_descriptors);
    try testing.expectEqual(@as(u32, 2048 + 8), table.buffers_needed);
    try testing.expectEqual(@as(usize, 2), table.chunks.len);
    try testing.expectEqual(ChunkType.zero_fill, table.chunks[0].type);
    try testing.expectEqual(ChunkType.terminator, table.chunks[1].type);
}

test "the data fork checksum is the CRC-32 of the data fork" {
    var volume: [4096]u8 = undefined;
    fillPattern(&volume, 1);
    const image = try writeAlloc(&volume, .{});
    defer testing.allocator.free(image);
    const t = try internal.parseTrailer(image);
    try testing.expect(t.data_fork_length > 0);
    try testing.expectEqual(Crc32.hash(image[0..t.data_fork_length]), t.data_checksum);
}

test "round trip of data that is not a whole number of chunks" {
    const volume = try testing.allocator.alloc(u8, 5 * 512 + 3 * 4096);
    defer testing.allocator.free(volume);
    fillPattern(volume, 2);
    try expectRoundTrip(volume, .{ .chunk_sectors = 8 });
}

test "round trip with zero runs in the middle and at the end" {
    const chunk = 8 * 512;
    const volume = try testing.allocator.alloc(u8, 7 * chunk + 1024);
    defer testing.allocator.free(volume);
    fillPattern(volume, 3);
    @memset(volume[chunk .. 3 * chunk], 0); // two zero chunks
    @memset(volume[6 * chunk ..], 0); // a zero chunk and a short zero tail

    const image = try writeAlloc(volume, .{ .chunk_sectors = 8 });
    defer testing.allocator.free(image);
    const back = try internal.extract(testing.allocator, image);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, volume, back);

    const t = try internal.parseTrailer(image);
    const entries = try internal.parseEntries(testing.allocator, image[t.xml_offset..][0..t.xml_length], "blkx");
    defer internal.freeEntries(testing.allocator, entries);
    const table = try internal.parseBlockTable(testing.allocator, entries[0].data);
    defer testing.allocator.free(table.chunks);
    const want = [_]ChunkType{ .zlib, .zero_fill, .zero_fill, .zlib, .zlib, .zlib, .zero_fill, .zero_fill, .terminator };
    try testing.expectEqual(want.len, table.chunks.len);
    for (want, table.chunks) |w, c| try testing.expectEqual(w, c.type);
    // The short tail covers two sectors and the terminator follows it.
    try testing.expectEqual(@as(u64, 2), table.chunks[7].sector_count);
    try testing.expectEqual(@as(u64, 7 * 8 + 2), table.chunks[8].sector);
    for (table.chunks) |c| if (c.type == .zero_fill) try testing.expectEqual(@as(u64, 0), c.length);
}

test "round trip with the default 1 MiB chunks" {
    const volume = try testing.allocator.alloc(u8, 2 * 1024 * 1024 + 512 * 3);
    defer testing.allocator.free(volume);
    fillPattern(volume, 4);
    @memset(volume[100_000..1_500_000], 0);
    try expectRoundTrip(volume, .{});
}

test "incompressible chunks are stored raw" {
    var volume: [2048]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(5);
    prng.random().bytes(&volume);
    const image = try writeAlloc(&volume, .{});
    defer testing.allocator.free(image);
    const t = try internal.parseTrailer(image);
    try testing.expectEqual(@as(u64, volume.len), t.data_fork_length);
    try testing.expectEqualSlices(u8, &volume, image[0..volume.len]);
    const back = try internal.extract(testing.allocator, image);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, &volume, back);
}

test "running out of memory is error.OutOfMemory, never WriteFailed" {
    var volume: [3 * 4096]u8 = undefined;
    fillPattern(&volume, 7);
    try testing.checkAllAllocationFailures(testing.allocator, writeDiscarding, .{&volume});
}

fn writeDiscarding(allocator: Allocator, volume: []const u8) !void {
    var discard: Writer.Discarding = .init(&.{});
    try write(allocator, &discard.writer, volume, .{ .chunk_sectors = 8 });
}

test "output is deterministic" {
    var volume: [8192]u8 = undefined;
    fillPattern(&volume, 6);
    const a = try writeAlloc(&volume, .{});
    defer testing.allocator.free(a);
    const b = try writeAlloc(&volume, .{});
    defer testing.allocator.free(b);
    try testing.expectEqualSlices(u8, a, b);

    // No random segment ID: hdiutil leaves the segment fields zero.
    const t = try internal.parseTrailer(a);
    try testing.expectEqual(@as(u32, 0), t.segment_number);
    try testing.expectEqual(@as(u32, 0), t.segment_count);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0)), &t.segment_id);
}

test "extract rejects a corrupted chunk" {
    var volume: [4096]u8 = undefined;
    fillPattern(&volume, 7);
    const image = try writeAlloc(&volume, .{});
    defer testing.allocator.free(image);
    image[10] ^= 0xff;
    const result = internal.extract(testing.allocator, image);
    if (result) |bytes| testing.allocator.free(bytes) else |_| {}
    try testing.expectError(error.ChecksumMismatch, result);
}

test "rejects volumes that are empty or not whole sectors" {
    try testing.expectError(error.EmptyVolume, writeAlloc("", .{}));
    try testing.expectError(error.NotSectorAligned, writeAlloc(&@as([513]u8, @splat(0)), .{}));
    try testing.expectError(error.InvalidChunkSize, writeAlloc(&zero_sector, .{ .chunk_sectors = 0 }));
}

test "validate reports what write would refuse, without writing" {
    try testing.expectError(error.EmptyVolume, validate("", .{}));
    try testing.expectError(error.NotSectorAligned, validate(&@as([513]u8, @splat(0)), .{}));
    try testing.expectError(error.InvalidChunkSize, validate(&zero_sector, .{ .chunk_sectors = 0 }));
    try validate(&zero_sector, .{});
}

test "master checksum matches one hdiutil computed" {
    // The blkx checksums and master checksum of a GPT image that hdiutil
    // made on macOS 26 (`hdiutil create -srcfolder -format UDZO`).
    try testing.expectEqual(@as(u32, 0xc33c8fe0), masterChecksum(&.{
        0x50bb1f91, 0x87d171f2, 0x51fef548, 0x00000000,
        0xcf1b7ef3, 0x00000000, 0x51fef548, 0xe2c508ba,
    }));
}

test "the reader leaves ignored sectors out of a table's checksum" {
    // hdiutil gives a table of free space, all "ignore" chunks, checksum 0.
    var mish: Writer.Allocating = .init(testing.allocator);
    defer mish.deinit();
    try writeMish(&mish.writer, .{
        .sector_count = 6,
        .buffers_needed = 2056,
        .block_descriptors = 3,
        .checksum = 0,
    }, &.{
        .{ .type = .ignore, .sector = 0, .sector_count = 6, .offset = 0, .length = 0 },
        .{ .type = .terminator, .sector = 6, .sector_count = 0, .offset = 0, .length = 0 },
    });
    var image: Writer.Allocating = .init(testing.allocator);
    defer image.deinit();
    try writePlist(&image.writer, &.{.{ .name = " (Apple_Free : 3)", .id = 2, .mish = mish.written() }});
    const xml_len = image.written().len;
    try writeKoly(&image.writer, .{
        .data_fork_length = 0,
        .xml_offset = 0,
        .xml_length = xml_len,
        .data_checksum = 0,
        .master_checksum = masterChecksum(&.{0}),
        .sector_count = 6,
    });
    const back = try internal.extract(testing.allocator, image.written());
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, &@as([6 * 512]u8, @splat(0)), back);
}
