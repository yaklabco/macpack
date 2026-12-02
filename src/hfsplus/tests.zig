// SPDX-License-Identifier: Apache-2.0

//! Tests for the HFS+ volume writer.
//!
//! Golden-byte tests pin the volume header, the B-tree header records and
//! the catalog records against values worked out by hand from TN1150. The
//! rest read whole images back with `parse`, a small reader written for
//! these tests, and compare what it finds with the tree that went in.

const std = @import("std");
const hfsplus = @import("../hfsplus.zig");
const btree = @import("btree.zig");
const unicode = @import("../unicode.zig");
const Tree = hfsplus.Tree;

const testing = std.testing;
const gpa = testing.allocator;

/// The default timestamp, 2001-01-01 UTC, as an HFS+ date: seconds since
/// 1904-01-01. 1904 to 1970 is 66 years with 17 leap days.
const hfs_2001: u32 = 978_307_200 + (66 * 365 + 17) * 86_400;

fn rd16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}

fn rd32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

fn rd64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .big);
}

fn put16(bytes: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .big);
}

fn put32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .big);
}

fn put64(bytes: []u8, offset: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[offset..][0..8], value, .big);
}

fn build(tree: *const Tree, options: hfsplus.Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try hfsplus.write(gpa, testing.io, &out.writer, tree, options);
    return out.toOwnedSlice();
}

/// One file named "a" holding "hello", on a volume named "Demo".
fn helloTree() !Tree {
    var tree: Tree = try .init(gpa);
    errdefer tree.deinit();
    _ = try tree.addFile(.root, "a", .{ .bytes = "hello" }, .file);
    return tree;
}

// The hello volume with 4096-byte blocks:
//
//   block 0     boot blocks and volume header
//   block 1     allocation file
//   block 2     extents overflow B-tree, one 4096-byte node
//   blocks 3-6  catalog B-tree, two 8192-byte nodes
//   block 7     the file's data
//   block 8     alternate volume header

test "volume header" {
    var tree = try helloTree();
    defer tree.deinit();
    const image = try build(&tree, .{ .volume_name = "Demo", .utc_offset = 3600 });
    defer gpa.free(image);
    try testing.expectEqual(@as(usize, 9 * 4096), image.len);

    var want: [512]u8 = @splat(0);
    put16(&want, 0, 0x482b); // signature 'H+'
    put16(&want, 2, 4); // version
    put32(&want, 4, 1 << 8); // attributes: kHFSVolumeUnmountedBit
    @memcpy(want[8..12], "10.0"); // lastMountedVersion
    put32(&want, 12, 0); // journalInfoBlock
    put32(&want, 16, hfs_2001 + 3600); // createDate, local time
    put32(&want, 20, hfs_2001); // modifyDate
    put32(&want, 24, 0); // backupDate
    put32(&want, 28, hfs_2001); // checkedDate
    put32(&want, 32, 1); // fileCount
    put32(&want, 36, 0); // folderCount, without the root
    put32(&want, 40, 4096); // blockSize
    put32(&want, 44, 9); // totalBlocks
    put32(&want, 48, 0); // freeBlocks
    put32(&want, 52, 8); // nextAllocation
    put32(&want, 56, 65536); // rsrcClumpSize
    put32(&want, 60, 65536); // dataClumpSize
    put32(&want, 64, 17); // nextCatalogID
    put32(&want, 68, 0); // writeCount
    put64(&want, 72, 1); // encodingsBitmap: MacRoman
    // finderInfo, 32 bytes at 80, stays zero.
    // allocationFile
    put64(&want, 112, 4096); // logicalSize
    put32(&want, 120, 4096); // clumpSize
    put32(&want, 124, 1); // totalBlocks
    put32(&want, 128, 1); // extents[0].startBlock
    put32(&want, 132, 1); // extents[0].blockCount
    // extentsFile
    put64(&want, 192, 4096);
    put32(&want, 200, 4096);
    put32(&want, 204, 1);
    put32(&want, 208, 2);
    put32(&want, 212, 1);
    // catalogFile
    put64(&want, 272, 16384);
    put32(&want, 280, 8192);
    put32(&want, 284, 4);
    put32(&want, 288, 3);
    put32(&want, 292, 4);
    // attributesFile at 352 and startupFile at 432 stay zero: neither
    // exists.

    try testing.expectEqualSlices(u8, &want, image[1024..1536]);
    // The alternate volume header is the same, 1024 bytes from the end.
    try testing.expectEqualSlices(u8, &want, image[image.len - 1024 ..][0..512]);
    // The boot blocks, the rest of block 0 and the last 512 bytes are zero.
    try testing.expect(std.mem.allEqual(u8, image[0..1024], 0));
    try testing.expect(std.mem.allEqual(u8, image[1536..4096], 0));
    try testing.expect(std.mem.allEqual(u8, image[8 * 4096 .. image.len - 1024], 0));
    try testing.expect(std.mem.allEqual(u8, image[image.len - 512 ..], 0));
}

test "B-tree header records" {
    var tree = try helloTree();
    defer tree.deinit();
    const image = try build(&tree, .{ .volume_name = "Demo" });
    defer gpa.free(image);

    // Extents overflow file: an empty tree in one 4096-byte node.
    const extents = image[2 * 4096 ..][0..4096];
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 3, 0, 0 }, extents[0..14]);
    var want_extents: [106]u8 = @splat(0);
    put16(&want_extents, 18, 4096); // nodeSize
    put16(&want_extents, 20, 10); // maxKeyLength: kHFSPlusExtentKeyMaximumLength
    put32(&want_extents, 22, 1); // totalNodes
    put32(&want_extents, 32, 4096); // clumpSize
    put32(&want_extents, 38, 2); // attributes: kBTBigKeysMask
    try testing.expectEqualSlices(u8, &want_extents, extents[14..120]);
    try testing.expectEqual(@as(u8, 0x80), extents[248]);

    // Catalog file: a header node and one leaf, 8192 bytes each.
    const catalog = image[3 * 4096 ..][0..16384];
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 3, 0, 0 }, catalog[0..14]);
    var want_catalog: [106]u8 = @splat(0);
    put16(&want_catalog, 0, 1); // treeDepth
    put32(&want_catalog, 2, 1); // rootNode
    put32(&want_catalog, 6, 4); // leafRecords
    put32(&want_catalog, 10, 1); // firstLeafNode
    put32(&want_catalog, 14, 1); // lastLeafNode
    put16(&want_catalog, 18, 8192); // nodeSize
    put16(&want_catalog, 20, 516); // maxKeyLength: kHFSPlusCatalogKeyMaximumLength
    put32(&want_catalog, 22, 2); // totalNodes
    put32(&want_catalog, 26, 0); // freeNodes
    put32(&want_catalog, 32, 8192); // clumpSize
    want_catalog[36] = 0; // btreeType: kHFSBTreeType
    want_catalog[37] = 0; // keyCompareType: reserved outside HFSX
    put32(&want_catalog, 38, 6); // attributes: big keys, variable index keys
    try testing.expectEqualSlices(u8, &want_catalog, catalog[14..120]);
    try testing.expectEqual(@as(u8, 0xc0), catalog[248]);
}

test "catalog records" {
    var tree = try helloTree();
    defer tree.deinit();
    const image = try build(&tree, .{ .volume_name = "Demo" });
    defer gpa.free(image);

    // The leaf is the second catalog node.
    const leaf = image[3 * 4096 + 8192 ..][0..8192];
    // No links, kind -1 (leaf), height 1, four records.
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 1, 0, 4, 0, 0 }, leaf[0..14]);
    // Offsets, last first: free space, then the four records.
    try testing.expectEqual(@as(u16, 14), rd16(leaf, 8190));
    try testing.expectEqual(@as(u16, 118), rd16(leaf, 8188));
    try testing.expectEqual(@as(u16, 144), rd16(leaf, 8186));
    try testing.expectEqual(@as(u16, 402), rd16(leaf, 8184));
    try testing.expectEqual(@as(u16, 422), rd16(leaf, 8182));

    // 1. The root folder's record: key (kHFSRootParentID, "Demo").
    try testing.expectEqualSlices(u8, &[_]u8{
        0x00, 0x0e, // keyLength: 4 + 2 + 2 * 4
        0x00, 0x00, 0x00, 0x01, // parentID
        0x00, 0x04, 0x00, 'D', 0x00, 'e', 0x00, 'm', 0x00, 'o', // nodeName
    }, leaf[14..30]);
    var folder: [88]u8 = @splat(0);
    put16(&folder, 0, 1); // recordType: kHFSPlusFolderRecord
    put16(&folder, 2, 0); // flags
    put32(&folder, 4, 1); // valence
    put32(&folder, 8, 2); // folderID: kHFSRootFolderID
    put32(&folder, 12, hfs_2001); // createDate
    put32(&folder, 16, hfs_2001); // contentModDate
    put32(&folder, 20, hfs_2001); // attributeModDate
    put32(&folder, 24, hfs_2001); // accessDate
    put32(&folder, 28, 0); // backupDate
    put32(&folder, 32, 99); // permissions.ownerID
    put32(&folder, 36, 99); // permissions.groupID
    put16(&folder, 42, 0o040755); // permissions.fileMode: S_IFDIR
    put32(&folder, 44, 0); // permissions.special
    // userInfo, finderInfo, textEncoding and reserved stay zero.
    try testing.expectEqualSlices(u8, &folder, leaf[30..118]);

    // 2. The root folder's thread record: key (kHFSRootFolderID, "").
    try testing.expectEqualSlices(u8, &[_]u8{
        0x00, 0x06, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, // key
        0x00, 0x03, // recordType: kHFSPlusFolderThreadRecord
        0x00, 0x00, // reserved
        0x00, 0x00, 0x00, 0x01, // parentID
        0x00, 0x04, 0x00, 'D', 0x00, 'e', 0x00, 'm', 0x00, 'o', // nodeName
    }, leaf[118..144]);

    // 3. The file's record: key (kHFSRootFolderID, "a").
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x08, 0x00, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 'a' }, leaf[144..154]);
    var file: [248]u8 = @splat(0);
    put16(&file, 0, 2); // recordType: kHFSPlusFileRecord
    put16(&file, 2, 0x0002); // flags: kHFSThreadExistsMask
    put32(&file, 8, 16); // fileID: kHFSFirstUserCatalogNodeID
    put32(&file, 12, hfs_2001); // createDate
    put32(&file, 16, hfs_2001); // contentModDate
    put32(&file, 20, hfs_2001); // attributeModDate
    put32(&file, 24, hfs_2001); // accessDate
    put32(&file, 32, 99); // permissions.ownerID
    put32(&file, 36, 99); // permissions.groupID
    put16(&file, 42, 0o100644); // permissions.fileMode: S_IFREG
    put32(&file, 44, 1); // permissions.special: one link
    // dataFork
    put64(&file, 88, 5); // logicalSize
    put32(&file, 100, 1); // totalBlocks
    put32(&file, 104, 7); // extents[0].startBlock
    put32(&file, 108, 1); // extents[0].blockCount
    // resourceFork, 80 bytes at 168, stays zero.
    try testing.expectEqualSlices(u8, &file, leaf[154..402]);

    // 4. The file's thread record: key (16, "").
    try testing.expectEqualSlices(u8, &[_]u8{
        0x00, 0x06, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, // key
        0x00, 0x04, // recordType: kHFSPlusFileThreadRecord
        0x00, 0x00, // reserved
        0x00, 0x00, 0x00, 0x02, // parentID
        0x00, 0x01, 0x00, 'a', // nodeName
    }, leaf[402..422]);

    // The file's data, then zeros to the end of its block.
    try testing.expectEqualStrings("hello", image[7 * 4096 ..][0..5]);
    try testing.expect(std.mem.allEqual(u8, image[7 * 4096 + 5 .. 8 * 4096], 0));
}

test "a symbolic link is a file of type 'slnk' holding its target" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    _ = try tree.addSymlink(.root, "Applications", "/Applications", .symlink);
    const image = try build(&tree, .{});
    defer gpa.free(image);

    var parsed = try parse(image);
    defer parsed.deinit();
    const link = parsed.find(2, "Applications").?;
    try testing.expect(!link.is_dir);
    try testing.expectEqual(@as(u16, 0o120755), link.mode); // S_IFLNK
    try testing.expectEqual(@as(u32, 0x736c6e6b), link.file_type); // 'slnk'
    try testing.expectEqual(@as(u32, 0x72686170), link.creator); // 'rhap'
    try testing.expectEqualStrings("/Applications", link.data);
    try expectHolds(&parsed, &tree, "Untitled");
}

test "the allocation file marks exactly the blocks in use" {
    var tree = try helloTree();
    defer tree.deinit();

    // Nine blocks, all in use.
    const full = try build(&tree, .{});
    defer gpa.free(full);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xff, 0x80, 0x00 }, full[4096..4099]);
    try testing.expect(std.mem.allEqual(u8, full[4099 .. 2 * 4096], 0));

    // Three free blocks: 8, 9 and 10. The alternate volume header moves to
    // block 11.
    const roomy = try build(&tree, .{ .slack = 3 * 4096 });
    defer gpa.free(roomy);
    try testing.expectEqual(@as(usize, 12 * 4096), roomy.len);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xff, 0x10, 0x00 }, roomy[4096..4099]);
    try testing.expectEqual(@as(u32, 12), rd32(roomy, 1024 + 44)); // totalBlocks
    try testing.expectEqual(@as(u32, 3), rd32(roomy, 1024 + 48)); // freeBlocks
    try testing.expectEqual(@as(u32, 8), rd32(roomy, 1024 + 52)); // nextAllocation
    try testing.expect(std.mem.allEqual(u8, roomy[8 * 4096 .. 11 * 4096], 0));
    var parsed = try parse(roomy);
    defer parsed.deinit();
}

test "slack is rounded up to whole blocks" {
    var tree = try helloTree();
    defer tree.deinit();
    const image = try build(&tree, .{ .slack = 4097 });
    defer gpa.free(image);
    try testing.expectEqual(@as(u32, 2), rd32(image, 1024 + 48));
    try testing.expectEqual(@as(usize, 11 * 4096), image.len);
}

test "the allocation file grows with the volume" {
    var tree = try helloTree();
    defer tree.deinit();
    // One 512-byte block of bitmap covers 4096 blocks. Without slack this
    // volume has 47. With 4096 free blocks the bitmap takes two blocks,
    // and everything after it moves up by one.
    const image = try build(&tree, .{ .block_size = 512, .slack = 4096 * 512 });
    defer gpa.free(image);
    try testing.expectEqual(@as(u32, 2), rd32(image, 1024 + 112 + 12)); // allocationFile.totalBlocks
    try testing.expectEqual(@as(u32, 5), rd32(image, 1024 + 192 + 16)); // extentsFile start
    try testing.expectEqual(@as(u32, 4096 + 48), rd32(image, 1024 + 44));
    try testing.expectEqual(@as(u32, 4096), rd32(image, 1024 + 48));
    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Untitled");
}

/// A tree shaped like a small app bundle next to an Applications link.
fn appTree() !Tree {
    var tree: Tree = try .init(gpa);
    errdefer tree.deinit();
    tree.setRootAttrs(.{ .mode = 0o775, .uid = 501, .gid = 20 });
    const app = try tree.addDir(.root, "Demo.app", .dir);
    const contents = try tree.addDir(app, "Contents", .dir);
    _ = try tree.addFile(contents, "Info.plist", .{ .bytes = "<plist/>\n" }, .file);
    _ = try tree.addFile(contents, "PkgInfo", .{ .bytes = "APPL????" }, .{ .mode = 0o444, .uid = 0, .gid = 80 });
    const macos = try tree.addDir(contents, "MacOS", .dir);
    _ = try tree.addFile(macos, "demo", .{ .bytes = &executable_bytes }, .executable);
    const resources = try tree.addDir(contents, "Resources", .{ .mode = 0o700, .uid = 501, .gid = 20 });
    _ = try tree.addFile(resources, "empty.txt", .{ .bytes = "" }, .file);
    _ = try tree.addDir(resources, "en.lproj", .dir);
    _ = try tree.addSymlink(contents, "Current", "MacOS/demo", .symlink);
    _ = try tree.addSymlink(.root, "Applications", "/Applications", .symlink);
    return tree;
}

/// Three and a bit blocks of bytes that are not all the same.
const executable_bytes: [3 * 4096 + 17]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var bytes: [3 * 4096 + 17]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 8));
    break :blk bytes;
};

test "an app-like tree reads back as it went in" {
    var tree = try appTree();
    defer tree.deinit();
    const image = try build(&tree, .{ .volume_name = "Demo" });
    defer gpa.free(image);

    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Demo");

    try testing.expectEqual(@as(u32, 6), parsed.file_count); // four files and two links
    try testing.expectEqual(@as(u32, 5), parsed.folder_count);
    try testing.expectEqual(@as(u32, 16 + 11), parsed.next_catalog_id);
    try testing.expectEqual(@as(u32, 0), parsed.free_blocks);

    const root = parsed.find(1, "Demo").?;
    try testing.expectEqual(@as(u16, 0o040775), root.mode);
    try testing.expectEqual(@as(u32, 501), root.uid);
    try testing.expectEqual(@as(u32, 20), root.gid);
    try testing.expectEqual(@as(u32, 2), root.valence);

    const app = parsed.find(2, "Demo.app").?;
    const contents = parsed.find(app.cnid, "Contents").?;
    try testing.expectEqual(@as(u32, 5), contents.valence);
    const pkginfo = parsed.find(contents.cnid, "PkgInfo").?;
    try testing.expectEqual(@as(u16, 0o100444), pkginfo.mode);
    try testing.expectEqual(@as(u32, 0), pkginfo.uid);
    try testing.expectEqual(@as(u32, 80), pkginfo.gid);
    const macos = parsed.find(contents.cnid, "MacOS").?;
    const demo = parsed.find(macos.cnid, "demo").?;
    try testing.expectEqual(@as(u16, 0o100755), demo.mode);
    try testing.expectEqual(@as(u32, 4), demo.blocks);
    try testing.expectEqualSlices(u8, &executable_bytes, demo.data);
    const resources = parsed.find(contents.cnid, "Resources").?;
    try testing.expectEqual(@as(u16, 0o040700), resources.mode);
    const empty = parsed.find(resources.cnid, "empty.txt").?;
    try testing.expectEqual(@as(u32, 0), empty.blocks);
    try testing.expectEqual(@as(u32, 0), empty.start);
    const lproj = parsed.find(resources.cnid, "en.lproj").?;
    try testing.expectEqual(@as(u32, 0), lproj.valence);

    // Names are found whatever their case, as on any HFS+ volume.
    try testing.expect(parsed.find(contents.cnid, "info.PLIST") != null);
}

test "catalog node IDs and file data follow the order of the tree" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    // Added in reverse name order.
    const z = try tree.addDir(.root, "z", .dir);
    _ = try tree.addFile(z, "second", .{ .bytes = "2" }, .file);
    _ = try tree.addFile(.root, "a", .{ .bytes = "3" }, .file);
    const image = try build(&tree, .{});
    defer gpa.free(image);

    var parsed = try parse(image);
    defer parsed.deinit();
    const dir = parsed.find(2, "z").?;
    const second = parsed.find(dir.cnid, "second").?;
    const a = parsed.find(2, "a").?;
    try testing.expectEqual(@as(u32, 16), dir.cnid);
    try testing.expectEqual(@as(u32, 17), second.cnid);
    try testing.expectEqual(@as(u32, 18), a.cnid);
    try testing.expectEqual(second.start + 1, a.start);
}

test "the same tree gives the same bytes" {
    var first_tree = try appTree();
    defer first_tree.deinit();
    var second_tree = try appTree();
    defer second_tree.deinit();
    const first = try build(&first_tree, .{ .volume_name = "Demo" });
    defer gpa.free(first);
    const second = try build(&second_tree, .{ .volume_name = "Demo" });
    defer gpa.free(second);
    try testing.expectEqualSlices(u8, first, second);
}

test "size reports the image length before anything is written" {
    var tree = try appTree();
    defer tree.deinit();
    var volume: hfsplus.Volume = try .init(gpa, testing.io, &tree, .{ .slack = 10_000 });
    defer volume.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try volume.write(testing.io, &out.writer);
    try testing.expectEqual(volume.size(), out.written().len);
    try testing.expectEqual(@as(u64, 0), volume.size() % 4096);
}

test "the timestamp sets every date, and the offset only the header's creation date" {
    var tree = try appTree();
    defer tree.deinit();
    // 2026-12-02 00:00:00 UTC, built in a zone five hours west.
    const unix: i64 = 1_796_169_600;
    const hfs: u32 = @intCast(unix + 2_082_844_800);
    const image = try build(&tree, .{ .timestamp = unix, .utc_offset = -5 * 3600 });
    defer gpa.free(image);

    try testing.expectEqual(hfs - 5 * 3600, rd32(image, 1024 + 16)); // createDate
    try testing.expectEqual(hfs, rd32(image, 1024 + 20)); // modifyDate
    try testing.expectEqual(@as(u32, 0), rd32(image, 1024 + 24)); // backupDate
    try testing.expectEqual(hfs, rd32(image, 1024 + 28)); // checkedDate

    var parsed = try parse(image);
    defer parsed.deinit();
    for (parsed.entries) |entry| {
        try testing.expectEqualSlices(u32, &.{ hfs, hfs, hfs, hfs, 0 }, &entry.dates);
    }
}

test "rejects timestamps that HFS+ cannot hold" {
    var tree = try helloTree();
    defer tree.deinit();
    // HFS+ dates are unsigned 32-bit seconds from 1904-01-01.
    const first: i64 = -2_082_844_800;
    const last: i64 = first + 0xffff_ffff;
    for ([_]i64{ first, last }) |ok| {
        const image = try build(&tree, .{ .timestamp = ok });
        gpa.free(image);
    }
    try testing.expectError(error.InvalidTimestamp, build(&tree, .{ .timestamp = first - 1 }));
    try testing.expectError(error.InvalidTimestamp, build(&tree, .{ .timestamp = last + 1 }));
    // The local creation date must fit too.
    try testing.expectError(error.InvalidTimestamp, build(&tree, .{ .timestamp = first, .utc_offset = -1 }));
    try testing.expectError(error.InvalidTimestamp, build(&tree, .{ .timestamp = last, .utc_offset = 1 }));
}

test "names that differ only in case cannot share a folder" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    const docs = try tree.addDir(.root, "docs", .dir);
    _ = try tree.addFile(docs, "README", .{ .bytes = "upper" }, .file);
    const clash = try tree.addFile(docs, "readme", .{ .bytes = "lower" }, .file);

    var diagnostic: hfsplus.Diagnostic = .{};
    try testing.expectError(error.DuplicateName, build(&tree, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(clash, diagnostic.node.?);
}

test "the same name twice in a folder is a duplicate, whatever the kinds" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    _ = try tree.addDir(.root, "thing", .dir);
    const clash = try tree.addSymlink(.root, "thing", "elsewhere", .symlink);
    var diagnostic: hfsplus.Diagnostic = .{};
    try testing.expectError(error.DuplicateName, build(&tree, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(clash, diagnostic.node.?);
}

test "names that differ only in case may live in different folders" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    const upper = try tree.addDir(.root, "Upper", .dir);
    const lower = try tree.addDir(.root, "lower", .dir);
    _ = try tree.addFile(upper, "README", .{ .bytes = "upper" }, .file);
    _ = try tree.addFile(lower, "readme", .{ .bytes = "lower" }, .file);
    const image = try build(&tree, .{});
    defer gpa.free(image);
    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Untitled");
}

test "catalog keys are in case-insensitive order" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    // In byte order the upper case names would all come first.
    for ([_][]const u8{ "delta", "Charlie", "bravo", "Alpha", "_under", "Zulu", "echo" }) |name| {
        _ = try tree.addFile(.root, name, .{ .bytes = name }, .file);
    }
    const image = try build(&tree, .{});
    defer gpa.free(image);
    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Untitled");

    // Entries come back in catalog order: the root, then its children.
    const want = [_][]const u8{ "Untitled", "_under", "Alpha", "bravo", "Charlie", "delta", "echo", "Zulu" };
    try testing.expectEqual(want.len, parsed.entries.len);
    for (want, parsed.entries) |name, entry| try testing.expectEqualStrings(name, entry.name);
}

/// A tree of `folders` folders, each nested in the one before it up to
/// `depth` levels, with `files_per_folder` files in each.
fn generatedTree(folders: u32, files_per_folder: u32, depth: u32, name_len: usize) !Tree {
    var tree: Tree = try .init(gpa);
    errdefer tree.deinit();
    var name_buf: [255]u8 = undefined;
    var parent: Tree.Id = .root;
    for (0..folders) |d| {
        if (d % depth == 0) parent = .root;
        parent = try tree.addDir(parent, try paddedName(&name_buf, "Folder", d, name_len), .dir);
        for (0..files_per_folder) |f| {
            // Mixed case, so that byte order and catalog order differ.
            const prefix = if (f % 2 == 0) "File" else "file";
            const name = try paddedName(&name_buf, prefix, f, name_len);
            // The tree borrows file bytes, so they must outlive this
            // function. The name buffer does not.
            _ = try tree.addFile(parent, name, .{ .bytes = generated_bytes[0 .. (d + f) % 7] }, .file);
        }
    }
    return tree;
}

/// File contents for `generatedTree`: a prefix of this, up to six bytes.
const generated_bytes = "macpack";

fn paddedName(buf: []u8, prefix: []const u8, n: usize, len: usize) ![]const u8 {
    const name = try std.fmt.bufPrint(buf, "{s}-{d}", .{ prefix, n });
    if (name.len >= len) return name;
    @memset(buf[name.len..len], 'x');
    return buf[0..len];
}

test "a large tree splits the catalog across leaves under an index node" {
    var tree = try generatedTree(40, 30, 8, 0);
    defer tree.deinit();
    const image = try build(&tree, .{});
    defer gpa.free(image);

    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Untitled");
    try testing.expectEqual(@as(u32, 1200), parsed.file_count);
    try testing.expectEqual(@as(u32, 40), parsed.folder_count);
    try testing.expectEqual(@as(u16, 2), parsed.catalog.depth);
    try testing.expect(parsed.catalog.leaf_nodes > 20);
    try testing.expectEqual(@as(u32, 1), parsed.catalog.index_nodes);
    try testing.expectEqual(@as(u32, 2 * 1241), parsed.catalog.leaf_records);

    // Spot checks against literals. `expectHolds` reads the expected bytes
    // back out of the tree, so on its own it cannot tell when the tree
    // itself holds the wrong bytes.
    const first = parsed.find(2, "Folder-0").?;
    try testing.expectEqualStrings("macp", parsed.find(first.cnid, "File-4").?.data);
    try testing.expectEqualStrings("", parsed.find(first.cnid, "File-0").?.data);
    // Folder-9 is nested in Folder-8, which starts a new chain in the root.
    const nested = parsed.find(parsed.find(2, "Folder-8").?.cnid, "Folder-9").?;
    try testing.expectEqualStrings("macpa", parsed.find(nested.cnid, "file-3").?.data);
    try testing.expectEqualStrings("m", parsed.find(nested.cnid, "file-27").?.data);
}

test "long names push the catalog to a second index level" {
    // A 255-character name makes a 518-byte key, so an 8192-byte index
    // node holds only fifteen pointer records.
    var tree = try generatedTree(10, 40, 3, 255);
    defer tree.deinit();
    const image = try build(&tree, .{});
    defer gpa.free(image);

    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Untitled");
    try testing.expectEqual(@as(u16, 3), parsed.catalog.depth);
    try testing.expect(parsed.catalog.index_nodes > 2);

    // A literal spot check, as in the test above.
    var folder_buf: [255]u8 = undefined;
    var file_buf: [255]u8 = undefined;
    const folder = parsed.find(2, try paddedName(&folder_buf, "Folder", 0, 255)).?;
    try testing.expectEqualStrings("ma", parsed.find(folder.cnid, try paddedName(&file_buf, "File", 2, 255)).?.data);
    try testing.expectEqualStrings("macpac", parsed.find(folder.cnid, try paddedName(&file_buf, "file", 27, 255)).?.data);
}

test "a name is stored decomposed, whichever form it was given in" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    // "café.txt" with a precomposed é (U+00E9).
    _ = try tree.addFile(.root, "caf\u{e9}.txt", .{ .bytes = "coffee" }, .file);
    // Hangul syllables become conjoining jamos.
    _ = try tree.addDir(.root, "\u{d55c}\u{ae00}", .dir);
    // A character outside the Basic Multilingual Plane is a surrogate pair.
    _ = try tree.addFile(.root, "\u{1f600}", .{ .bytes = "grin" }, .file);
    const image = try build(&tree, .{});
    defer gpa.free(image);

    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Untitled");

    const cafe = parsed.find(2, "caf\u{e9}.txt").?;
    try testing.expectEqualSlices(u16, &.{ 'c', 'a', 'f', 'e', 0x0301, '.', 't', 'x', 't' }, cafe.units);
    try testing.expectEqualStrings("coffee", cafe.data);
    // The decomposed spelling and another case find the same file.
    try testing.expectEqual(cafe, parsed.find(2, "cafe\u{301}.txt").?);
    try testing.expectEqual(cafe, parsed.find(2, "CAF\u{c9}.TXT").?);

    const hangul = parsed.find(2, "\u{d55c}\u{ae00}").?;
    try testing.expectEqualSlices(u16, &.{ 0x1112, 0x1161, 0x11ab, 0x1100, 0x1173, 0x11af }, hangul.units);
    try testing.expectEqualSlices(u16, &.{ 0xd83d, 0xde00 }, parsed.find(2, "\u{1f600}").?.units);

    // The catalog key of the Hangul folder, byte for byte: key length,
    // parent ID 2, six units.
    const key = [_]u8{ 0, 18, 0, 0, 0, 2, 0, 6, 0x11, 0x12, 0x11, 0x61, 0x11, 0xab, 0x11, 0x00, 0x11, 0x73, 0x11, 0xaf };
    try testing.expect(std.mem.indexOf(u8, image, &key) != null);
}

test "precomposed and decomposed spellings of a name are duplicates" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    _ = try tree.addFile(.root, "caf\u{e9}", .{ .bytes = "precomposed" }, .file);
    const clash = try tree.addFile(.root, "cafe\u{301}", .{ .bytes = "decomposed" }, .file);
    var diagnostic: hfsplus.Diagnostic = .{};
    try testing.expectError(error.DuplicateName, build(&tree, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(clash, diagnostic.node.?);
}

test "non-ASCII names that differ only in case cannot share a folder" {
    // É and é, Greek Ω and ω, Cyrillic Ж and ж.
    const pairs = [_][2][]const u8{
        .{ "\u{c9}t\u{e9}", "\u{e9}t\u{e9}" },
        .{ "\u{3a9}mega", "\u{3c9}MEGA" },
        .{ "\u{416}", "\u{436}" },
    };
    for (pairs) |pair| {
        var tree: Tree = try .init(gpa);
        defer tree.deinit();
        _ = try tree.addFile(.root, pair[0], .{ .bytes = "" }, .file);
        const clash = try tree.addDir(.root, pair[1], .dir);
        var diagnostic: hfsplus.Diagnostic = .{};
        try testing.expectError(error.DuplicateName, build(&tree, .{ .diagnostic = &diagnostic }));
        try testing.expectEqual(clash, diagnostic.node.?);
    }
}

test "a colon in a name is stored as a slash" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    // macOS shows a stored '/' as ':' in a POSIX path, so this is the
    // file a Mac user sees as "12/02 notes" in the Finder.
    _ = try tree.addFile(.root, "12:02 notes", .{ .bytes = "notes" }, .file);
    const image = try build(&tree, .{});
    defer gpa.free(image);

    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Untitled");
    const notes = parsed.find(2, "12:02 notes").?;
    try testing.expectEqualSlices(u16, &.{ '1', '2', '/', '0', '2', ' ', 'n', 'o', 't', 'e', 's' }, notes.units);
}

test "catalog keys with non-ASCII names are in HFS+ order" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    const names = [_][]const u8{
        "Zebra",
        "\u{d55c}\u{ae00}", // Hangul
        "\u{e9}clair", // éclair
        "apple",
        "\u{c5}ngstr\u{f6}m", // Ångström
        "\u{436}uk", // Cyrillic
        "\u{3a9}mega", // Greek
    };
    for (names) |name| _ = try tree.addFile(.root, name, .{ .bytes = name }, .file);
    const image = try build(&tree, .{});
    defer gpa.free(image);
    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Untitled");

    // Names compare unit by unit after decomposition and case folding. Å
    // is 'A' and a combining ring (U+030A), which sorts after the 'p' of
    // "apple". é is 'e' and U+0301, so "éclair" sorts under 'e'. Greek
    // (U+03xx), Cyrillic (U+04xx) and the Hangul jamos (U+11xx) follow in
    // code order.
    const want = [_][]const u8{
        "Untitled",
        "apple",
        "A\u{30a}ngstro\u{308}m",
        "e\u{301}clair",
        "Zebra",
        "\u{3a9}mega",
        "\u{436}uk",
        "\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}",
    };
    try testing.expectEqual(want.len, parsed.entries.len);
    for (want, parsed.entries) |name, entry| try testing.expectEqualStrings(name, entry.name);
}

test "the volume name may be non-ASCII" {
    var tree = try helloTree();
    defer tree.deinit();
    const image = try build(&tree, .{ .volume_name = "Caf\u{e9}" });
    defer gpa.free(image);
    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Caf\u{e9}");
    try testing.expectEqualSlices(u16, &.{ 'C', 'a', 'f', 'e', 0x0301 }, parsed.entries[0].units);
}

test "reports the entry whose name is not valid UTF-8" {
    for ([_][]const u8{ "\xff\xfe", "half \xc3", "\u{fffe}" }) |name| {
        var tree: Tree = try .init(gpa);
        defer tree.deinit();
        _ = try tree.addFile(.root, "fine", .{ .bytes = "" }, .file);
        const bad = try tree.addFile(.root, name, .{ .bytes = "" }, .file);
        var diagnostic: hfsplus.Diagnostic = .{};
        try testing.expectError(error.InvalidUtf8, build(&tree, .{ .diagnostic = &diagnostic }));
        try testing.expectEqual(bad, diagnostic.node.?);
    }
}

test "a name is limited to 255 UTF-16 units after decomposition" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    // Each precomposed é (two bytes of UTF-8) is two units once decomposed,
    // so 127 of them and an 'x' make 255 units, and 128 make 256.
    var too_long: [256]u8 = undefined;
    for (0..128) |i| too_long[2 * i ..][0..2].* = "\u{e9}".*;
    var fits = too_long;
    fits[254] = 'x';
    _ = try tree.addFile(.root, fits[0..255], .{ .bytes = "" }, .file);
    const image = try build(&tree, .{});
    gpa.free(image);
    _ = try tree.addFile(.root, &too_long, .{ .bytes = "" }, .file);
    try testing.expectError(error.NameTooLong, build(&tree, .{}));
}

test "every block size from 512 to 65536 gives a consistent volume" {
    var tree = try appTree();
    defer tree.deinit();
    var block_size: u32 = 512;
    while (block_size <= 65536) : (block_size *= 2) {
        const image = try build(&tree, .{ .block_size = block_size, .slack = 3 * block_size });
        defer gpa.free(image);
        try testing.expectEqual(block_size, rd32(image, 1024 + 40));
        var parsed = try parse(image);
        defer parsed.deinit();
        try expectHolds(&parsed, &tree, "Untitled");
        try testing.expectEqual(@as(u32, 3), parsed.free_blocks);
    }
}

test "512-byte blocks: three blocks for the header and two for its copy" {
    var tree = try helloTree();
    defer tree.deinit();
    const image = try build(&tree, .{ .block_size = 512 });
    defer gpa.free(image);
    // 3 header, 1 allocation, 8 extents, 32 catalog, 1 data, 2 tail.
    try testing.expectEqual(@as(u32, 47), rd32(image, 1024 + 44));
    try testing.expectEqual(@as(u32, 3), rd32(image, 1024 + 112 + 16)); // allocationFile start
    try testing.expectEqualSlices(u8, image[1024..1536], image[image.len - 1024 ..][0..512]);
    // 47 bits set.
    try testing.expectEqualSlices(u8, &[_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe, 0x00 }, image[3 * 512 ..][0..7]);
}

test "rejects block sizes that are not a power of two from 512 to 65536" {
    var tree = try helloTree();
    defer tree.deinit();
    for ([_]u32{ 0, 1, 256, 1000, 4095, 131072 }) |block_size| {
        try testing.expectError(error.InvalidBlockSize, build(&tree, .{ .block_size = block_size }));
    }
}

test "rejects an empty volume name and one that is too long" {
    var tree = try helloTree();
    defer tree.deinit();
    try testing.expectError(error.InvalidVolumeName, build(&tree, .{ .volume_name = "" }));
    const long: [256]u8 = @splat('v');
    try testing.expectError(error.NameTooLong, build(&tree, .{ .volume_name = &long }));
    const image = try build(&tree, .{ .volume_name = long[0..255] });
    gpa.free(image);
}

test "reports the entry whose name is too long" {
    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    const long: [256]u8 = @splat('n');
    _ = try tree.addFile(.root, "fine", .{ .bytes = "" }, .file);
    const bad = try tree.addFile(.root, &long, .{ .bytes = "" }, .file);
    var diagnostic: hfsplus.Diagnostic = .{};
    try testing.expectError(error.NameTooLong, build(&tree, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(bad, diagnostic.node.?);
}

test "a file can be read from disk when the volume is written" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "payload.bin", .data = &executable_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "nothing", .data = "" });

    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    _ = try tree.addFile(.root, "payload", .{ .path = .{ .dir = tmp.dir, .sub_path = "payload.bin" } }, .file);
    _ = try tree.addFile(.root, "nothing", .{ .path = .{ .dir = tmp.dir, .sub_path = "nothing" } }, .file);
    _ = try tree.addFile(.root, "after", .{ .bytes = "after" }, .file);

    const image = try build(&tree, .{});
    defer gpa.free(image);
    var parsed = try parse(image);
    defer parsed.deinit();
    try testing.expectEqualSlices(u8, &executable_bytes, parsed.find(2, "payload").?.data);
    try testing.expectEqualStrings("", parsed.find(2, "nothing").?.data);
    try testing.expectEqualStrings("after", parsed.find(2, "after").?.data);
}

test "writing fails if a file changed size after planning" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    _ = try tree.addFile(.root, "f", .{ .path = .{ .dir = tmp.dir, .sub_path = "f" } }, .file);

    for ([_][]const u8{ "shorter", "longer than before" }) |changed| {
        try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "ten bytes!" });
        var volume: hfsplus.Volume = try .init(gpa, io, &tree, .{});
        defer volume.deinit();
        try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = changed });
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try testing.expectError(error.FileChanged, volume.write(io, &out.writer));
    }
}

test "planning fails if a file to read is missing or is a folder" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "folder", .default_dir);

    var tree: Tree = try .init(gpa);
    defer tree.deinit();
    const missing = try tree.addFile(.root, "f", .{ .path = .{ .dir = tmp.dir, .sub_path = "missing" } }, .file);
    var diagnostic: hfsplus.Diagnostic = .{};
    try testing.expectError(error.FileNotFound, build(&tree, .{ .diagnostic = &diagnostic }));
    try testing.expectEqual(missing, diagnostic.node.?);

    var other: Tree = try .init(gpa);
    defer other.deinit();
    _ = try other.addFile(.root, "f", .{ .path = .{ .dir = tmp.dir, .sub_path = "folder" } }, .file);
    try testing.expectError(error.UnsupportedFileType, build(&other, .{}));
}

test "a directory loaded from disk reads back from the volume" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Demo.app/Contents/MacOS");
    try tmp.dir.createDirPath(io, "Demo.app/Contents/Resources/empty");
    try tmp.dir.writeFile(io, .{ .sub_path = "Demo.app/Contents/Info.plist", .data = "<plist/>\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Demo.app/Contents/MacOS/demo", .data = &executable_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "Demo.app/Contents/Resources/empty.txt", .data = "" });
    try tmp.dir.symLink(io, "/Applications", "Applications", .{ .is_directory = true });

    var tree = try Tree.fromDir(gpa, io, tmp.dir, .{});
    defer tree.deinit();
    const image = try build(&tree, .{ .volume_name = "Demo" });
    defer gpa.free(image);

    var parsed = try parse(image);
    defer parsed.deinit();
    try expectHolds(&parsed, &tree, "Demo");
    try testing.expectEqual(@as(u32, 4), parsed.file_count);
    try testing.expectEqual(@as(u32, 5), parsed.folder_count);
    const app = parsed.find(2, "Demo.app").?;
    const contents = parsed.find(app.cnid, "Contents").?;
    const macos = parsed.find(contents.cnid, "MacOS").?;
    try testing.expectEqualSlices(u8, &executable_bytes, parsed.find(macos.cnid, "demo").?.data);
    try testing.expectEqualStrings("/Applications", parsed.find(2, "Applications").?.data);
}

test "planning frees everything when allocation fails" {
    var tree = try generatedTree(4, 20, 2, 0);
    defer tree.deinit();
    try testing.checkAllAllocationFailures(gpa, planOnce, .{&tree});
}

fn planOnce(allocator: std.mem.Allocator, tree: *const Tree) !void {
    var volume: hfsplus.Volume = try .init(allocator, testing.io, tree, .{});
    volume.deinit();
}

// A reader for the tests, written from TN1150 and sharing no code with the
// writer except the name functions.

const Entry = struct {
    parent: u32,
    /// The catalog name as stored, in UTF-8.
    name: []const u8,
    /// The catalog name as stored: UTF-16 code units.
    units: []const u16,
    cnid: u32,
    is_dir: bool,
    valence: u32,
    /// createDate, contentModDate, attributeModDate, accessDate, backupDate.
    dates: [5]u32,
    uid: u32,
    gid: u32,
    mode: u16,
    special: u32,
    file_type: u32,
    creator: u32,
    /// The data fork.
    data: []const u8,
    start: u32,
    blocks: u32,
};

const Thread = struct {
    cnid: u32,
    record_type: u16,
    parent: u32,
    units: []const u16,
};

const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    /// In catalog order.
    entries: []const Entry,
    block_size: u32,
    total_blocks: u32,
    free_blocks: u32,
    file_count: u32,
    folder_count: u32,
    next_catalog_id: u32,
    catalog: btree.Summary,

    fn deinit(parsed: *Parsed) void {
        parsed.arena.deinit();
    }

    /// Look a name up as the file system would: by its stored form, without
    /// regard to case.
    fn find(parsed: *const Parsed, parent: u32, name: []const u8) ?*const Entry {
        var buf: [unicode.max_name_units]u16 = undefined;
        const wanted = unicode.hfsNameBuf(&buf, name) catch return null;
        for (parsed.entries) |*entry| {
            if (entry.parent == parent and unicode.compareNames(entry.units, wanted) == .eq) return entry;
        }
        return null;
    }
};

const Fork = struct {
    size: u64,
    start: u32,
    blocks: u32,
};

/// Read an HFSPlusForkData whose data, if any, is one extent.
fn readFork(bytes: []const u8, block_size: u32) !Fork {
    const fork: Fork = .{ .size = rd64(bytes, 0), .start = rd32(bytes, 16), .blocks = rd32(bytes, 12) };
    try testing.expectEqual(fork.blocks, rd32(bytes, 20));
    try testing.expect(std.mem.allEqual(u8, bytes[24..80], 0));
    try testing.expectEqual(std.math.divCeil(u64, fork.size, block_size) catch unreachable, fork.blocks);
    if (fork.blocks == 0) try testing.expectEqual(@as(u32, 0), fork.start);
    return fork;
}

fn catalogOrder(_: void, a: []const u8, b: []const u8) std.math.Order {
    const parent_order = std.math.order(rd32(a, 2), rd32(b, 2));
    if (parent_order != .eq) return parent_order;
    var a_buf: [255]u16 = undefined;
    var b_buf: [255]u16 = undefined;
    return unicode.compareNames(keyName(a, &a_buf), keyName(b, &b_buf));
}

fn keyName(key: []const u8, buf: *[255]u16) []const u16 {
    const len = rd16(key, 6);
    for (buf[0..len], 0..) |*unit, i| unit.* = rd16(key, 8 + 2 * i);
    return buf[0..len];
}

fn bytewise(_: void, a: []const u8, b: []const u8) std.math.Order {
    return std.mem.order(u8, a, b);
}

/// The code units of an HFSUniStr255.
fn nameUnits(arena: std.mem.Allocator, bytes: []const u8) ![]const u16 {
    const units = try arena.alloc(u16, rd16(bytes, 0));
    for (units, 0..) |*unit, i| unit.* = rd16(bytes, 2 + 2 * i);
    return units;
}

/// Read a volume image and check everything in it against everything else:
/// both volume headers, the special files, both B-trees, every catalog
/// record and its thread, valences, counts and the allocation file.
fn parse(image: []const u8) !Parsed {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const header = image[1024..1536];
    try testing.expectEqualSlices(u8, header, image[image.len - 1024 ..][0..512]);
    try testing.expectEqual(@as(u16, 0x482b), rd16(header, 0));
    try testing.expectEqual(@as(u16, 4), rd16(header, 2));
    const block_size = rd32(header, 40);
    const total_blocks = rd32(header, 44);
    try testing.expectEqual(image.len, @as(usize, total_blocks) * block_size);

    // Mark every block something claims, and fail if two things claim one.
    const used = try arena.alloc(bool, total_blocks);
    @memset(used, false);
    const mark = struct {
        fn mark(map: []bool, start: u64, count: u64) !void {
            for (map[@intCast(start)..][0..@intCast(count)]) |*b| {
                try testing.expect(!b.*);
                b.* = true;
            }
        }
    }.mark;
    const header_blocks = try std.math.divCeil(u32, 1536, block_size);
    const tail_blocks = try std.math.divCeil(u32, 1024, block_size);
    try mark(used, 0, header_blocks);
    try mark(used, total_blocks - tail_blocks, tail_blocks);

    const allocation = try readFork(header[112..192], block_size);
    const extents = try readFork(header[192..272], block_size);
    const catalog = try readFork(header[272..352], block_size);
    try testing.expect(std.mem.allEqual(u8, header[352..512], 0));
    for ([_]Fork{ allocation, extents, catalog }) |fork| {
        try testing.expectEqual(@as(u64, fork.blocks) * block_size, fork.size);
        try mark(used, fork.start, fork.blocks);
    }

    const extents_image = image[@as(usize, extents.start) * block_size ..][0..@intCast(extents.size)];
    const extents_summary = try btree.check(extents_image, {}, bytewise);
    try testing.expectEqual(@as(u16, 0), extents_summary.depth);

    const catalog_image = image[@as(usize, catalog.start) * block_size ..][0..@intCast(catalog.size)];
    const summary = try btree.check(catalog_image, {}, catalogOrder);
    const node_size: usize = rd16(catalog_image, 14 + 18);

    var entries: std.ArrayList(Entry) = .empty;
    var threads: std.ArrayList(Thread) = .empty;
    var node_number = rd32(catalog_image, 14 + 10); // firstLeafNode
    while (node_number != 0) {
        const node = catalog_image[node_number * node_size ..][0..node_size];
        for (0..rd16(node, 10)) |i| {
            const record = node[rd16(node, node_size - 2 * (i + 1))..rd16(node, node_size - 2 * (i + 2))];
            const key_len = rd16(record, 0);
            const name_len = rd16(record, 6);
            try testing.expectEqual(@as(usize, 6 + 2 * @as(usize, name_len)), key_len);
            const parent = rd32(record, 2);
            const units = try nameUnits(arena, record[6..]);
            const data = record[2 + key_len ..];
            const record_type = rd16(data, 0);
            switch (record_type) {
                1, 2 => {
                    try testing.expect(units.len != 0);
                    try testing.expectEqual(@as(usize, if (record_type == 1) 88 else 248), data.len);
                    var entry: Entry = .{
                        .parent = parent,
                        .name = try std.unicode.utf16LeToUtf8Alloc(arena, units),
                        .units = units,
                        .cnid = rd32(data, 8),
                        .is_dir = record_type == 1,
                        .valence = 0,
                        .dates = undefined,
                        .uid = rd32(data, 32),
                        .gid = rd32(data, 36),
                        .mode = rd16(data, 42),
                        .special = rd32(data, 44),
                        .file_type = rd32(data, 48),
                        .creator = rd32(data, 52),
                        .data = "",
                        .start = 0,
                        .blocks = 0,
                    };
                    for (&entry.dates, 0..) |*date, d| date.* = rd32(data, 12 + 4 * d);
                    try testing.expectEqual(@as(u16, 0), rd16(data, 40)); // adminFlags, ownerFlags
                    try testing.expectEqual(@as(u32, 0), rd32(data, 80)); // textEncoding
                    try testing.expectEqual(@as(u32, 0), rd32(data, 84)); // reserved
                    if (entry.is_dir) {
                        try testing.expectEqual(@as(u16, 0), rd16(data, 2)); // flags
                        entry.valence = rd32(data, 4);
                        try testing.expectEqual(@as(u16, 0o040000), entry.mode & 0o170000);
                        try testing.expectEqual(@as(u32, 0), entry.special);
                        try testing.expect(std.mem.allEqual(u8, data[48..80], 0));
                    } else {
                        try testing.expectEqual(@as(u16, 2), rd16(data, 2)); // kHFSThreadExistsMask
                        try testing.expectEqual(@as(u32, 0), rd32(data, 4)); // reserved1
                        try testing.expectEqual(@as(u32, 1), entry.special);
                        try testing.expect(std.mem.allEqual(u8, data[56..80], 0));
                        const fork = try readFork(data[88..168], block_size);
                        try testing.expect(std.mem.allEqual(u8, data[168..248], 0)); // resourceFork
                        try mark(used, fork.start, fork.blocks);
                        const bytes = image[@as(usize, fork.start) * block_size ..][0 .. @as(usize, fork.blocks) * block_size];
                        entry.data = bytes[0..@intCast(fork.size)];
                        try testing.expect(std.mem.allEqual(u8, bytes[@intCast(fork.size)..], 0));
                        entry.start = fork.start;
                        entry.blocks = fork.blocks;
                        const is_link = entry.mode & 0o170000 == 0o120000;
                        if (!is_link) try testing.expectEqual(@as(u16, 0o100000), entry.mode & 0o170000);
                        // Only links carry a type and creator.
                        try testing.expectEqual(@as(u32, if (is_link) 0x736c6e6b else 0), entry.file_type);
                        try testing.expectEqual(@as(u32, if (is_link) 0x72686170 else 0), entry.creator);
                    }
                    try entries.append(arena, entry);
                },
                3, 4 => {
                    try testing.expectEqual(@as(usize, 0), units.len);
                    try testing.expectEqual(@as(u16, 0), rd16(data, 2));
                    const thread_units = try nameUnits(arena, data[8..]);
                    try testing.expectEqual(10 + 2 * thread_units.len, data.len);
                    try threads.append(arena, .{
                        .cnid = parent,
                        .record_type = record_type,
                        .parent = rd32(data, 4),
                        .units = thread_units,
                    });
                },
                else => return error.UnknownCatalogRecord,
            }
        }
        node_number = rd32(node, 0);
    }
    try testing.expectEqual(summary.leaf_records, @as(u32, @intCast(entries.items.len + threads.items.len)));

    // Every file and folder has one thread record, which leads back to it.
    try testing.expectEqual(entries.items.len, threads.items.len);
    var files: u32 = 0;
    var folders: u32 = 0;
    var max_cnid: u32 = 0;
    for (entries.items) |entry| {
        if (entry.is_dir) folders += 1 else files += 1;
        max_cnid = @max(max_cnid, entry.cnid);
        var found: u32 = 0;
        for (threads.items) |thread| {
            if (thread.cnid != entry.cnid) continue;
            found += 1;
            try testing.expectEqual(@as(u16, if (entry.is_dir) 3 else 4), thread.record_type);
            try testing.expectEqual(entry.parent, thread.parent);
            try testing.expectEqualSlices(u16, entry.units, thread.units);
        }
        try testing.expectEqual(@as(u32, 1), found);

        var children: u32 = 0;
        var parent_is_dir = entry.parent == 1;
        for (entries.items) |other| {
            if (other.parent == entry.cnid) children += 1;
            if (other.cnid == entry.parent) parent_is_dir = other.is_dir;
        }
        try testing.expect(parent_is_dir);
        try testing.expectEqual(children, entry.valence);
        try testing.expect(entry.cnid == 2 or entry.cnid >= 16);
    }

    // The root folder is the only child of kHFSRootParentID.
    try testing.expectEqual(@as(u32, 1), entries.items[0].parent);
    try testing.expectEqual(@as(u32, 2), entries.items[0].cnid);
    if (entries.items.len > 1) try testing.expect(entries.items[1].parent != 1);

    try testing.expectEqual(files, rd32(header, 32));
    try testing.expectEqual(folders - 1, rd32(header, 36));
    try testing.expect(rd32(header, 64) > max_cnid);

    // The allocation file agrees with what was found, bit for bit.
    const bitmap = image[@as(usize, allocation.start) * block_size ..][0..@intCast(allocation.size)];
    var free: u32 = 0;
    for (0..bitmap.len * 8) |block| {
        const set = bitmap[block / 8] & (@as(u8, 0x80) >> @intCast(block % 8)) != 0;
        try testing.expectEqual(block < total_blocks and used[block], set);
        if (block < total_blocks and !used[block]) free += 1;
    }
    try testing.expectEqual(free, rd32(header, 48));
    // Free blocks hold zeros.
    for (used, 0..) |u, block| {
        if (!u) try testing.expect(std.mem.allEqual(u8, image[block * block_size ..][0..block_size], 0));
    }
    try testing.expect(rd32(header, 52) < total_blocks); // nextAllocation

    return .{
        .arena = arena_state,
        .entries = try entries.toOwnedSlice(arena),
        .block_size = block_size,
        .total_blocks = total_blocks,
        .free_blocks = free,
        .file_count = files,
        .folder_count = folders - 1,
        .next_catalog_id = rd32(header, 64),
        .catalog = summary,
    };
}

/// Check that the volume holds exactly the tree: every entry, with its
/// kind, mode, owner, group and contents, and nothing else.
fn expectHolds(parsed: *const Parsed, tree: *const Tree, volume_name: []const u8) !void {
    const nodes = tree.nodes.items;
    try testing.expectEqual(nodes.len, parsed.entries.len);
    const cnids = try gpa.alloc(u32, nodes.len);
    defer gpa.free(cnids);

    for (nodes, 0..) |node, i| {
        const entry = if (i == 0)
            parsed.find(1, volume_name) orelse return error.RootFolderNotFound
        else
            parsed.find(cnids[@backingInt(node.parent)], node.name) orelse return error.EntryNotFound;
        cnids[i] = entry.cnid;
        if (i != 0) {
            // The stored name is the given one in the form HFS+ keeps.
            const stored = try unicode.hfsName(gpa, node.name);
            defer gpa.free(stored);
            try testing.expectEqualSlices(u16, stored, entry.units);
        }
        try testing.expectEqual(@as(u16, node.attrs.mode), entry.mode & 0o7777);
        try testing.expectEqual(node.attrs.uid, entry.uid);
        try testing.expectEqual(node.attrs.gid, entry.gid);
        switch (node.kind) {
            .dir => try testing.expect(entry.is_dir),
            .file => |source| {
                try testing.expectEqual(@as(u16, 0o100000), entry.mode & 0o170000);
                switch (source) {
                    .bytes => |bytes| try testing.expectEqualSlices(u8, bytes, entry.data),
                    .path => |path| {
                        const bytes = try path.dir.readFileAlloc(testing.io, path.sub_path, gpa, .unlimited);
                        defer gpa.free(bytes);
                        try testing.expectEqualSlices(u8, bytes, entry.data);
                    },
                }
            },
            .symlink => |target| {
                try testing.expectEqual(@as(u16, 0o120000), entry.mode & 0o170000);
                try testing.expectEqualStrings(target, entry.data);
            },
        }
    }
}
