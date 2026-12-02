// SPDX-License-Identifier: Apache-2.0

//! HFS+ volumes: build a complete volume image from a directory tree.
//!
//! The image is the raw volume, with no partition map, written from
//! Apple's TN1150 "HFS Plus Volume Format". It is a plain HFS+ volume:
//! signature 'H+', version 4, case-insensitive names, no journal.
//!
//! ```zig
//! var tree: hfsplus.Tree = try .init(gpa);
//! defer tree.deinit();
//! const app = try tree.addDir(.root, "Demo.app", .dir);
//! _ = try tree.addFile(app, "demo", .{ .bytes = exe }, .executable);
//! _ = try tree.addSymlink(.root, "Applications", "/Applications", .symlink);
//! try hfsplus.write(gpa, io, writer, &tree, .{ .volume_name = "Demo" });
//! ```
//!
//! The volume is laid out in this order:
//!
//! 1. the reserved boot blocks and the volume header
//! 2. the allocation file, one bit per allocation block
//! 3. the extents overflow B-tree, which is empty
//! 4. the catalog B-tree
//! 5. the data of each file and symbolic link, in the order of the tree
//! 6. free space, if any was asked for
//! 7. the alternate volume header
//!
//! Every file is one contiguous extent, so nothing overflows into the
//! extents B-tree. There are no resource forks, hard links, extended
//! attributes or attributes file.

const std = @import("std");
const btree = @import("hfsplus/btree.zig");
const unicode = @import("unicode.zig");

pub const Tree = @import("hfsplus/Tree.zig");

/// 2001-01-01 00:00:00 UTC, in seconds since the Unix epoch.
pub const default_timestamp: i64 = 978_307_200;

pub const Options = struct {
    /// The name of the volume, which is also the name of its root folder.
    volume_name: []const u8 = "Untitled",
    /// The allocation block size in bytes: a power of two from 512 to
    /// 65536.
    block_size: u32 = 4096,
    /// Free space to leave on the volume, in bytes. Rounded up to whole
    /// allocation blocks. The volume is otherwise exactly as large as its
    /// contents need.
    slack: u64 = 0,
    /// The date given to the volume and to everything on it, in seconds
    /// since the Unix epoch. The default is fixed, so that the same tree
    /// always gives the same bytes. HFS+ dates run from 1904 to 2040.
    timestamp: i64 = default_timestamp,
    /// Seconds east of UTC. TN1150 stores the volume header's creation
    /// date in local time and every other date in GMT, so this shifts that
    /// one field and nothing else.
    utc_offset: i32 = 0,
    /// Filled in when `Volume.init` fails because of one entry.
    diagnostic: ?*Diagnostic = null,
};

pub const Diagnostic = struct {
    /// The entry the error is about. See `Tree.pathAlloc`.
    node: ?Tree.Id = null,
};

pub const InitError = error{
    /// The block size is not a power of two from 512 to 65536.
    InvalidBlockSize,
    /// The volume name is empty.
    InvalidVolumeName,
    /// The timestamp is outside 1904 to 2040.
    InvalidTimestamp,
    /// Two entries of one folder have the same name, or names that differ
    /// only in case. An HFS+ volume holds one of them at most.
    DuplicateName,
    /// A file to read from disk is not a regular file.
    UnsupportedFileType,
    /// The catalog needs more nodes than one B-tree header node can map.
    TooManyEntries,
    /// The volume would pass 2^32 allocation blocks.
    VolumeTooLarge,
} || unicode.NameError || std.Io.Dir.StatFileError;

pub const WriteError = error{
    /// A file read from disk is not the size it was when the volume was
    /// planned.
    FileChanged,
    ReadFailed,
} || std.Io.Writer.Error || std.Io.File.OpenError || std.Io.File.StatError;

/// A run of allocation blocks.
pub const Extent = struct {
    start: u32,
    count: u32,
};

/// Where everything is on the volume, in allocation blocks.
pub const Layout = struct {
    block_size: u32,
    total_blocks: u32,
    free_blocks: u32,
    /// The blocks holding the boot blocks and the volume header.
    header_blocks: u32,
    allocation: Extent,
    extents: Extent,
    catalog: Extent,
    /// All file data, end to end.
    data: Extent,
    /// The blocks holding the alternate volume header.
    tail_blocks: u32,
};

/// Seconds from the HFS+ epoch, 1904-01-01, to the Unix epoch.
const hfs_epoch_offset: i64 = 2_082_844_800;

// TN1150, Node Sizes: the sizes Mac OS X uses.
const catalog_node_size = 8192;
const extents_node_size = 4096;

/// kHFSPlusCatalogKeyMaximumLength.
const catalog_max_key_length = 516;
/// kHFSPlusExtentKeyMaximumLength.
const extents_max_key_length = 10;

const root_parent_id = 1; // kHFSRootParentID
const root_folder_id = 2; // kHFSRootFolderID
const first_user_id = 16; // kHFSFirstUserCatalogNodeID

/// The volume's default clump size, a hint for growing files.
const default_clump_size = 65536;

// Offsets within a catalog file record (HFSPlusCatalogFile).
const file_record_size = 248;
const folder_record_size = 88;
const data_fork_offset = 88;
/// `extents[0].startBlock` within an HFSPlusForkData.
const fork_start_offset = 16;

/// A planned volume: everything is decided, nothing is written yet.
pub const Volume = struct {
    /// Owns everything below.
    arena: std.heap.ArenaAllocator,
    tree: *const Tree,
    layout: Layout,
    header: [512]u8,
    /// The catalog's leaf records, in key order.
    records: []const []const u8,
    catalog: btree.Plan,
    /// The size of each tree entry's data fork, in bytes.
    sizes: []const u64,

    /// Plan a volume holding `tree`. The tree, and everything its files
    /// borrow, must outlive the volume and must not change until it is
    /// written. `io` is used to find the size of files that are read from
    /// disk.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, tree: *const Tree, options: Options) InitError!Volume {
        const block_size = options.block_size;
        if (block_size < 512 or block_size > 65536 or !std.math.isPowerOfTwo(block_size)) {
            return error.InvalidBlockSize;
        }
        const date = try hfsDate(options.timestamp);
        const local_date = try hfsDate(std.math.add(i64, options.timestamp, options.utc_offset) catch
            return error.InvalidTimestamp);
        if (options.volume_name.len == 0) return error.InvalidVolumeName;

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        const nodes = tree.nodes.items;
        if (nodes.len > std.math.maxInt(u32) - first_user_id) return error.TooManyEntries;

        // Names, fork sizes and the number of children of each folder.
        const names = try arena.alloc([]const u16, nodes.len);
        const sizes = try arena.alloc(u64, nodes.len);
        const valences = try arena.alloc(u32, nodes.len);
        @memset(valences, 0);
        for (nodes, 0..) |node, i| {
            errdefer if (i != 0) blame(options, i);
            names[i] = try unicode.hfsName(arena, if (i == 0) options.volume_name else node.name);
            sizes[i] = switch (node.kind) {
                .dir => 0,
                .symlink => |target| target.len,
                .file => |source| switch (source) {
                    .bytes => |bytes| bytes.len,
                    .path => |path| from_disk: {
                        const stat = try path.dir.statFile(io, path.sub_path, .{});
                        if (stat.kind != .file) return error.UnsupportedFileType;
                        break :from_disk stat.size;
                    },
                },
            };
            if (i != 0) valences[@backingInt(node.parent)] += 1;
        }

        // File data goes end to end, in the order of the tree. Starts are
        // relative to the first data block until the layout is known.
        const starts = try arena.alloc(u64, nodes.len);
        var data_blocks: u64 = 0;
        for (sizes, starts) |fork_size, *start| {
            start.* = data_blocks;
            data_blocks += blocksFor(fork_size, block_size);
        }
        if (data_blocks > std.math.maxInt(u32)) return error.VolumeTooLarge;

        // Two catalog records for each entry: its own, keyed by parent and
        // name, and its thread record, keyed by its ID.
        const sorted = try arena.alloc(Record, nodes.len * 2);
        var file_count: u32 = 0;
        for (nodes, 0..) |node, i| {
            const id = nodeId(i);
            const parent_id: u32 = if (i == 0) root_parent_id else nodeId(@backingInt(node.parent));
            if (node.kind != .dir) file_count += 1;
            sorted[2 * i] = .{
                .parent = parent_id,
                .name = names[i],
                .node = @intCast(i),
                .bytes = try entryRecord(arena, .{
                    .parent_id = parent_id,
                    .name = names[i],
                    .id = id,
                    .node = node,
                    .valence = valences[i],
                    .date = date,
                    .size = sizes[i],
                    .start = @intCast(starts[i]),
                    .blocks = @intCast(blocksFor(sizes[i], block_size)),
                }),
            };
            sorted[2 * i + 1] = .{
                .parent = id,
                .name = &.{},
                .node = @intCast(i),
                .bytes = try threadRecord(arena, id, parent_id, names[i], node.kind == .dir),
            };
        }
        std.mem.sort(Record, sorted, {}, Record.lessThan);
        for (sorted[0 .. sorted.len - 1], sorted[1..]) |a, b| {
            if (Record.order(a, b) == .eq) {
                blame(options, @max(a.node, b.node));
                return error.DuplicateName;
            }
        }

        const records = try arena.alloc([]const u8, sorted.len);
        for (records, sorted) |*bytes, record| bytes.* = record.bytes;
        const catalog = btree.Plan.init(arena, records, catalog_node_size) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyNodes => return error.TooManyEntries,
            // Catalog records are well formed and far smaller than a node.
            error.InvalidRecord, error.RecordTooLarge => unreachable,
        };

        const layout = try planLayout(block_size, catalog.usedNodes(), @intCast(data_blocks), options.slack);

        // Now that the data has a place, make the file extents absolute.
        for (sorted) |record| {
            if (record.name.len == 0 or sizes[record.node] == 0) continue;
            const field = record.bytes[keySize(record.name) + data_fork_offset + fork_start_offset ..][0..4];
            std.mem.writeInt(u32, field, layout.data.start + std.mem.readInt(u32, field, .big), .big);
        }

        return .{
            .arena = arena_state,
            .tree = tree,
            .layout = layout,
            .header = volumeHeader(layout, .{
                .create_date = local_date,
                .date = date,
                .file_count = file_count,
                .folder_count = @as(u32, @intCast(nodes.len)) - 1 - file_count,
                .next_catalog_id = nodeId(nodes.len),
            }),
            .records = records,
            .catalog = catalog,
            .sizes = sizes,
        };
    }

    pub fn deinit(volume: *Volume) void {
        volume.arena.deinit();
        volume.* = undefined;
    }

    /// The size of the volume image in bytes.
    pub fn size(volume: *const Volume) u64 {
        return @as(u64, volume.layout.total_blocks) * volume.layout.block_size;
    }

    /// Write the volume image: exactly `size()` bytes.
    pub fn write(volume: *const Volume, io: std.Io, w: *std.Io.Writer) WriteError!void {
        const layout = volume.layout;
        const block_size: u64 = layout.block_size;

        // The first 1024 bytes are reserved for boot blocks.
        try zeros(w, 1024);
        try w.writeAll(&volume.header);
        try zeros(w, layout.header_blocks * block_size - 1536);

        try writeAllocationFile(w, layout);

        try btree.Plan.empty(extents_node_size).write(w, &.{}, .{
            .total_nodes = @intCast(layout.extents.count * block_size / extents_node_size),
            .max_key_length = extents_max_key_length,
            .clump_size = @max(extents_node_size, layout.block_size),
            .attributes = btree.big_keys_mask,
        });
        try volume.catalog.write(w, volume.records, .{
            .total_nodes = @intCast(layout.catalog.count * block_size / catalog_node_size),
            .max_key_length = catalog_max_key_length,
            .clump_size = @max(catalog_node_size, layout.block_size),
            .attributes = btree.big_keys_mask | btree.variable_index_keys_mask,
        });

        for (volume.tree.nodes.items, volume.sizes) |node, fork_size| {
            if (fork_size == 0) continue;
            switch (node.kind) {
                .dir => unreachable,
                .symlink => |target| try w.writeAll(target),
                .file => |source| switch (source) {
                    .bytes => |bytes| try w.writeAll(bytes),
                    .path => |path| try copyFile(io, w, path, fork_size),
                },
            }
            try zeros(w, blocksFor(fork_size, layout.block_size) * block_size - fork_size);
        }

        try zeros(w, layout.free_blocks * block_size);

        // The alternate volume header sits 1024 bytes from the end. The
        // last 512 bytes are reserved.
        try zeros(w, layout.tail_blocks * block_size - 1024);
        try w.writeAll(&volume.header);
        try zeros(w, 512);
    }
};

/// The catalog node ID of the tree entry at `index`. The root folder has
/// a fixed ID. The rest count up from the first ID open to users.
fn nodeId(index: usize) u32 {
    return if (index == 0) root_folder_id else @intCast(first_user_id - 1 + index);
}

fn blame(options: Options, index: usize) void {
    if (options.diagnostic) |diagnostic| diagnostic.node = @fromBackingInt(@intCast(index));
}

fn hfsDate(unix: i64) error{InvalidTimestamp}!u32 {
    const seconds = std.math.add(i64, unix, hfs_epoch_offset) catch return error.InvalidTimestamp;
    return std.math.cast(u32, seconds) orelse error.InvalidTimestamp;
}

fn blocksFor(bytes: u64, block_size: u32) u64 {
    return std.math.divCeil(u64, bytes, block_size) catch unreachable;
}

fn planLayout(block_size: u32, catalog_nodes: u32, data_blocks: u32, slack: u64) error{VolumeTooLarge}!Layout {
    // TN1150: the blocks holding the first 1536 bytes and the last 1024
    // are always in use.
    const header_blocks: u32 = @intCast(blocksFor(1536, block_size));
    const tail_blocks: u32 = @intCast(blocksFor(1024, block_size));
    const extents_blocks: u32 = @intCast(blocksFor(extents_node_size, block_size));
    const catalog_blocks = blocksFor(@as(u64, catalog_nodes) * catalog_node_size, block_size);
    const slack_blocks = blocksFor(slack, block_size);

    // The allocation file has one bit for every block, its own included.
    const fixed = header_blocks + extents_blocks + catalog_blocks + data_blocks + slack_blocks + tail_blocks;
    const bits_per_block = @as(u64, block_size) * 8;
    var allocation_blocks: u64 = 1;
    while (true) {
        const needed = std.math.divCeil(u64, fixed + allocation_blocks, bits_per_block) catch unreachable;
        if (needed == allocation_blocks) break;
        allocation_blocks = needed;
    }
    const total = fixed + allocation_blocks;
    if (total > std.math.maxInt(u32)) return error.VolumeTooLarge;

    const allocation: Extent = .{ .start = header_blocks, .count = @intCast(allocation_blocks) };
    const extents: Extent = .{ .start = allocation.start + allocation.count, .count = extents_blocks };
    const catalog: Extent = .{ .start = extents.start + extents.count, .count = @intCast(catalog_blocks) };
    return .{
        .block_size = block_size,
        .total_blocks = @intCast(total),
        .free_blocks = @intCast(slack_blocks),
        .header_blocks = header_blocks,
        .allocation = allocation,
        .extents = extents,
        .catalog = catalog,
        .data = .{ .start = catalog.start + catalog.count, .count = data_blocks },
        .tail_blocks = tail_blocks,
    };
}

const HeaderFields = struct {
    create_date: u32,
    date: u32,
    file_count: u32,
    folder_count: u32,
    next_catalog_id: u32,
};

/// HFSPlusVolumeHeader.
fn volumeHeader(layout: Layout, fields: HeaderFields) [512]u8 {
    var h: [512]u8 = @splat(0);
    std.mem.writeInt(u16, h[0..2], 0x482b, .big); // signature: 'H+'
    std.mem.writeInt(u16, h[2..4], 4, .big); // version
    std.mem.writeInt(u32, h[4..8], 1 << 8, .big); // attributes: kHFSVolumeUnmountedBit
    h[8..12].* = "10.0".*; // lastMountedVersion
    // journalInfoBlock stays zero: there is no journal.
    std.mem.writeInt(u32, h[16..20], fields.create_date, .big); // local time
    std.mem.writeInt(u32, h[20..24], fields.date, .big); // modifyDate
    // backupDate stays zero.
    std.mem.writeInt(u32, h[28..32], fields.date, .big); // checkedDate
    std.mem.writeInt(u32, h[32..36], fields.file_count, .big);
    std.mem.writeInt(u32, h[36..40], fields.folder_count, .big);
    std.mem.writeInt(u32, h[40..44], layout.block_size, .big);
    std.mem.writeInt(u32, h[44..48], layout.total_blocks, .big);
    std.mem.writeInt(u32, h[48..52], layout.free_blocks, .big);
    std.mem.writeInt(u32, h[52..56], layout.data.start + layout.data.count, .big); // nextAllocation
    std.mem.writeInt(u32, h[56..60], default_clump_size, .big); // rsrcClumpSize
    std.mem.writeInt(u32, h[60..64], default_clump_size, .big); // dataClumpSize
    std.mem.writeInt(u32, h[64..68], fields.next_catalog_id, .big);
    // writeCount stays zero.
    std.mem.writeInt(u64, h[72..80], 1, .big); // encodingsBitmap: MacRoman
    // finderInfo stays zero: nothing to boot, no window to open.
    forkData(h[112..192], layout.allocation, layout.block_size, layout.block_size);
    forkData(h[192..272], layout.extents, layout.block_size, @max(extents_node_size, layout.block_size));
    forkData(h[272..352], layout.catalog, layout.block_size, @max(catalog_node_size, layout.block_size));
    // attributesFile and startupFile stay zero: neither exists.
    return h;
}

/// HFSPlusForkData for a special file, which fills its one extent.
fn forkData(out: *[80]u8, extent: Extent, block_size: u32, clump_size: u32) void {
    std.mem.writeInt(u64, out[0..8], @as(u64, extent.count) * block_size, .big); // logicalSize
    std.mem.writeInt(u32, out[8..12], clump_size, .big);
    std.mem.writeInt(u32, out[12..16], extent.count, .big); // totalBlocks
    std.mem.writeInt(u32, out[16..20], extent.start, .big);
    std.mem.writeInt(u32, out[20..24], extent.count, .big);
}

/// A catalog leaf record with the parts of its key that order it.
const Record = struct {
    parent: u32,
    name: []const u16,
    /// The tree entry the record belongs to.
    node: u32,
    bytes: []u8,

    /// TN1150, Catalog File Key: by parent ID, then by name.
    fn order(a: Record, b: Record) std.math.Order {
        const by_parent = std.math.order(a.parent, b.parent);
        if (by_parent != .eq) return by_parent;
        return unicode.compareNames(a.name, b.name);
    }

    fn lessThan(_: void, a: Record, b: Record) bool {
        return order(a, b) == .lt;
    }
};

/// The size of an HFSPlusCatalogKey with its length field.
fn keySize(name: []const u16) usize {
    return 2 + 4 + 2 + 2 * name.len;
}

/// HFSPlusCatalogKey. Returns the bytes after it.
fn putKey(out: []u8, parent_id: u32, name: []const u16) []u8 {
    std.mem.writeInt(u16, out[0..2], @intCast(keySize(name) - 2), .big); // keyLength
    std.mem.writeInt(u32, out[2..6], parent_id, .big);
    return putName(out[6..], name);
}

/// HFSUniStr255. Returns the bytes after it.
fn putName(out: []u8, name: []const u16) []u8 {
    std.mem.writeInt(u16, out[0..2], @intCast(name.len), .big);
    for (name, 0..) |unit, i| std.mem.writeInt(u16, out[2 + 2 * i ..][0..2], unit, .big);
    return out[2 + 2 * name.len ..];
}

const EntryFields = struct {
    parent_id: u32,
    name: []const u16,
    id: u32,
    node: Tree.Node,
    valence: u32,
    date: u32,
    size: u64,
    start: u32,
    blocks: u32,
};

/// The key and HFSPlusCatalogFolder or HFSPlusCatalogFile of one entry.
fn entryRecord(arena: std.mem.Allocator, f: EntryFields) error{OutOfMemory}![]u8 {
    const is_dir = f.node.kind == .dir;
    const data_size: usize = if (is_dir) folder_record_size else file_record_size;
    const bytes = try arena.alloc(u8, keySize(f.name) + data_size);
    @memset(bytes, 0);
    const d = putKey(bytes, f.parent_id, f.name);

    // The two records share their layout up to the fork data.
    std.mem.writeInt(u16, d[0..2], if (is_dir) 1 else 2, .big); // recordType
    if (is_dir) {
        // flags stay zero: TN1150 defines none for folders.
        std.mem.writeInt(u32, d[4..8], f.valence, .big);
    } else {
        std.mem.writeInt(u16, d[2..4], 0x0002, .big); // flags: kHFSThreadExistsMask
    }
    std.mem.writeInt(u32, d[8..12], f.id, .big); // folderID or fileID
    // createDate, contentModDate, attributeModDate, accessDate. backupDate
    // stays zero.
    for (0..4) |i| std.mem.writeInt(u32, d[12 + 4 * i ..][0..4], f.date, .big);

    // HFSPlusBSDInfo.
    const file_type: u16 = switch (f.node.kind) {
        .dir => 0o040000, // S_IFDIR
        .file => 0o100000, // S_IFREG
        .symlink => 0o120000, // S_IFLNK
    };
    std.mem.writeInt(u32, d[32..36], f.node.attrs.uid, .big); // ownerID
    std.mem.writeInt(u32, d[36..40], f.node.attrs.gid, .big); // groupID
    std.mem.writeInt(u16, d[42..44], file_type | f.node.attrs.mode, .big); // fileMode
    // special: a link count of one for files, reserved for folders.
    if (!is_dir) std.mem.writeInt(u32, d[44..48], 1, .big);

    if (f.node.kind == .symlink) {
        d[48..52].* = "slnk".*; // userInfo.fileType: kSymLinkFileType
        d[52..56].* = "rhap".*; // userInfo.fileCreator: kSymLinkCreator
    }
    // finderInfo, textEncoding (MacRoman) and the reserved field stay zero.

    if (!is_dir) {
        const fork = d[data_fork_offset..][0..80];
        std.mem.writeInt(u64, fork[0..8], f.size, .big); // logicalSize
        std.mem.writeInt(u32, fork[12..16], f.blocks, .big); // totalBlocks
        if (f.blocks != 0) {
            std.mem.writeInt(u32, fork[fork_start_offset..][0..4], f.start, .big);
            std.mem.writeInt(u32, fork[20..24], f.blocks, .big);
        }
        // The resource fork stays empty.
    }
    return bytes;
}

/// The key and HFSPlusCatalogThread of one entry.
fn threadRecord(
    arena: std.mem.Allocator,
    id: u32,
    parent_id: u32,
    name: []const u16,
    is_dir: bool,
) error{OutOfMemory}![]u8 {
    const bytes = try arena.alloc(u8, keySize(&.{}) + 8 + 2 + 2 * name.len);
    @memset(bytes, 0);
    const d = putKey(bytes, id, &.{});
    std.mem.writeInt(u16, d[0..2], if (is_dir) 3 else 4, .big); // recordType
    std.mem.writeInt(u32, d[4..8], parent_id, .big);
    _ = putName(d[8..], name);
    return bytes;
}

/// The allocation file: a bit for each block, most significant bit first,
/// set where the block is in use. Everything from the volume header to the
/// end of the file data is in use, and so is the alternate volume header.
fn writeAllocationFile(w: *std.Io.Writer, layout: Layout) std.Io.Writer.Error!void {
    const used = layout.data.start + layout.data.count;
    const bits = @as(u64, layout.allocation.count) * layout.block_size * 8;
    var bw: BitWriter = .{ .w = w };
    try bw.run(1, used);
    try bw.run(0, layout.free_blocks);
    try bw.run(1, layout.tail_blocks);
    try bw.run(0, bits - layout.total_blocks);
}

/// Writes runs of equal bits, most significant bit of each byte first.
const BitWriter = struct {
    w: *std.Io.Writer,
    partial: u8 = 0,
    partial_bits: u4 = 0,

    fn run(bw: *BitWriter, bit: u1, count: u64) std.Io.Writer.Error!void {
        var left = count;
        while (left != 0 and bw.partial_bits != 0) : (left -= 1) try bw.push(bit);
        try repeat(bw.w, if (bit == 1) 0xff else 0, left / 8);
        left %= 8;
        while (left != 0) : (left -= 1) try bw.push(bit);
    }

    fn push(bw: *BitWriter, bit: u1) std.Io.Writer.Error!void {
        bw.partial = bw.partial << 1 | bit;
        bw.partial_bits += 1;
        if (bw.partial_bits == 8) {
            try bw.w.writeByte(bw.partial);
            bw.partial = 0;
            bw.partial_bits = 0;
        }
    }
};

fn zeros(w: *std.Io.Writer, count: u64) std.Io.Writer.Error!void {
    return repeat(w, 0, count);
}

fn repeat(w: *std.Io.Writer, byte: u8, count: u64) std.Io.Writer.Error!void {
    var left = count;
    while (left != 0) {
        const chunk: usize = @intCast(@min(left, 1 << 30));
        try w.splatByteAll(byte, chunk);
        left -= chunk;
    }
}

/// Copy a file that must still be `size` bytes long.
fn copyFile(io: std.Io, w: *std.Io.Writer, path: Tree.Source.Path, size: u64) WriteError!void {
    const file = try path.dir.openFile(io, path.sub_path, .{});
    defer file.close(io);
    if ((try file.stat(io)).size != size) return error.FileChanged;
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    reader.interface.streamExact64(w, size) catch |err| switch (err) {
        error.EndOfStream => return error.FileChanged,
        error.ReadFailed => return error.ReadFailed,
        error.WriteFailed => return error.WriteFailed,
    };
}

/// Write an HFS+ volume image holding `tree` to `w`.
pub fn write(
    gpa: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
    tree: *const Tree,
    options: Options,
) (InitError || WriteError)!void {
    var volume: Volume = try .init(gpa, io, tree, options);
    defer volume.deinit();
    try volume.write(io, w);
}

test {
    _ = Tree;
    _ = btree;
    _ = unicode;
    _ = @import("hfsplus/tests.zig");
}
