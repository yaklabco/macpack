// SPDX-License-Identifier: Apache-2.0

//! HFS+ B-tree files, built in one pass from records that are already in
//! key order.
//!
//! The layout follows the B-Trees chapter of TN1150. Node 0 is the header
//! node. Leaf nodes come next, in key order, then each index level from the
//! bottom up, so the root is the last used node. Every node is filled as
//! far as it goes, because the tree is written once and never grown here.
//!
//! A record is a key followed by its data: a big-endian `UInt16` key length,
//! that many key bytes, then the data. Both parts have an even length.
//! Index nodes hold the full key of each child's first record, so the tree
//! must set `kBTVariableIndexKeysMask`, as the catalog does.

const std = @import("std");

pub const Error = error{
    /// A record has an odd length, or a key that runs past its end.
    InvalidRecord,
    /// A record does not fit in a node next to one other record.
    RecordTooLarge,
    /// The tree needs more nodes than the header node's map record tracks.
    TooManyNodes,
    OutOfMemory,
};

/// `BTNodeDescriptor.kind`.
pub const Kind = enum(i8) { leaf = -1, index = 0, header = 1, map = 2 };

/// `sizeof(BTNodeDescriptor)`.
pub const descriptor_size = 14;
/// `sizeof(BTHeaderRec)`.
pub const header_record_size = 106;
/// The reserved second record of a header node.
pub const user_record_size = 128;

/// `BTHeaderRec.attributes` bits.
pub const big_keys_mask: u32 = 0x2;
pub const variable_index_keys_mask: u32 = 0x4;

/// The header record fields that the caller decides.
pub const Header = struct {
    /// Nodes in the file, used or free. At least `Plan.usedNodes()`.
    total_nodes: u32,
    max_key_length: u16,
    clump_size: u32,
    attributes: u32,
    /// Reserved outside HFSX catalogs.
    key_compare_type: u8 = 0,
};

/// How many nodes the map record of a header node can track.
pub fn mapCapacity(node_size: u32) u32 {
    return (node_size - 256) * 8;
}

/// The key of a record, with its length prefix.
pub fn recordKey(record: []const u8) []const u8 {
    return record[0 .. 2 + @as(usize, std.mem.readInt(u16, record[0..2], .big))];
}

/// A run of entries held by one node. For a leaf the entries are records.
/// For an index node they are the nodes of the level below.
const Node = struct {
    first: u32,
    count: u32,
    /// The record with the smallest key under this node.
    first_record: u32,
};

/// Where each record of a tree goes.
pub const Plan = struct {
    node_size: u32,
    record_count: u32,
    /// Leaves first, the root's level last. Empty for a tree with no
    /// records.
    levels: []const []const Node,

    pub fn init(gpa: std.mem.Allocator, records: []const []const u8, node_size: u32) Error!Plan {
        std.debug.assert(std.math.isPowerOfTwo(node_size) and node_size >= 512 and node_size <= 32768);
        // Each node keeps one extra offset, for the start of its free space.
        const capacity = node_size - descriptor_size - 2;

        for (records) |record| {
            if (record.len < 2 or record.len % 2 != 0) return error.InvalidRecord;
            const key_len = 2 + @as(usize, std.mem.readInt(u16, record[0..2], .big));
            if (key_len % 2 != 0 or key_len > record.len) return error.InvalidRecord;
            // Two records must fit in a leaf, and two pointer records in an
            // index node.
            if (2 * (record.len + 2) > capacity or 2 * (key_len + 4 + 2) > capacity) return error.RecordTooLarge;
        }

        var levels: std.ArrayList([]const Node) = .empty;
        errdefer {
            for (levels.items) |nodes| gpa.free(nodes);
            levels.deinit(gpa);
        }

        if (records.len != 0) {
            var below: ?[]const Node = null;
            while (true) {
                const nodes = try pack(gpa, records, below, capacity);
                errdefer gpa.free(nodes);
                try levels.append(gpa, nodes);
                if (nodes.len == 1) break;
                below = nodes;
            }
        }

        const plan: Plan = .{
            .node_size = node_size,
            .record_count = @intCast(records.len),
            .levels = try levels.toOwnedSlice(gpa),
        };
        errdefer plan.deinit(gpa);
        if (plan.usedNodes() > mapCapacity(node_size)) return error.TooManyNodes;
        return plan;
    }

    /// A tree with no records: just the header node.
    pub fn empty(node_size: u32) Plan {
        return .{ .node_size = node_size, .record_count = 0, .levels = &.{} };
    }

    pub fn deinit(plan: Plan, gpa: std.mem.Allocator) void {
        for (plan.levels) |nodes| gpa.free(nodes);
        gpa.free(plan.levels);
    }

    /// Nodes in use, counting the header node.
    pub fn usedNodes(plan: Plan) u32 {
        var n: u32 = 1;
        for (plan.levels) |nodes| n += @intCast(nodes.len);
        return n;
    }

    /// The height of the root node. Zero for a tree with no records.
    pub fn depth(plan: Plan) u16 {
        return @intCast(plan.levels.len);
    }

    /// The node number of the first node of a level.
    fn levelBase(plan: Plan, level: usize) u32 {
        var n: u32 = 1;
        for (plan.levels[0..level]) |nodes| n += @intCast(nodes.len);
        return n;
    }

    /// Write the whole B-tree file: `header.total_nodes` nodes. `records`
    /// must be the records the plan was made from. Their data may have
    /// changed since, their keys and lengths may not.
    pub fn write(plan: Plan, w: *std.Io.Writer, records: []const []const u8, header: Header) std.Io.Writer.Error!void {
        const used = plan.usedNodes();
        std.debug.assert(records.len == plan.record_count);
        std.debug.assert(header.total_nodes >= used);

        var buf: [32768]u8 = undefined;
        const node = buf[0..plan.node_size];

        plan.headerNode(node, header);
        try w.writeAll(node);

        for (plan.levels, 0..) |nodes, level| {
            const base = plan.levelBase(level);
            for (nodes, 0..) |n, i| {
                @memset(node, 0);
                const number: u32 = base + @as(u32, @intCast(i));
                std.mem.writeInt(u32, node[0..4], if (i + 1 < nodes.len) number + 1 else 0, .big);
                std.mem.writeInt(u32, node[4..8], if (i > 0) number - 1 else 0, .big);
                node[8] = @bitCast(@backingInt(if (level == 0) Kind.leaf else Kind.index));
                node[9] = @intCast(level + 1);
                std.mem.writeInt(u16, node[10..12], @intCast(n.count), .big);

                var offset: usize = descriptor_size;
                for (0..n.count) |j| {
                    const entry = n.first + j;
                    std.mem.writeInt(u16, node[node.len - 2 * (j + 1) ..][0..2], @intCast(offset), .big);
                    if (level == 0) {
                        const record = records[entry];
                        @memcpy(node[offset..][0..record.len], record);
                        offset += record.len;
                    } else {
                        const child = plan.levels[level - 1][entry];
                        const key = recordKey(records[child.first_record]);
                        @memcpy(node[offset..][0..key.len], key);
                        offset += key.len;
                        const child_number = plan.levelBase(level - 1) + @as(u32, @intCast(entry));
                        std.mem.writeInt(u32, node[offset..][0..4], child_number, .big);
                        offset += 4;
                    }
                }
                std.mem.writeInt(u16, node[node.len - 2 * (n.count + 1) ..][0..2], @intCast(offset), .big);
                try w.writeAll(node);
            }
        }

        try w.splatByteAll(0, @as(usize, header.total_nodes - used) * plan.node_size);
    }

    fn headerNode(plan: Plan, node: []u8, header: Header) void {
        @memset(node, 0);
        const used = plan.usedNodes();
        const leaves: u32 = if (plan.levels.len == 0) 0 else @intCast(plan.levels[0].len);

        // Node descriptor. fLink stays zero: there are no map nodes.
        node[8] = @intCast(@backingInt(Kind.header));
        std.mem.writeInt(u16, node[10..12], 3, .big);

        const rec = node[descriptor_size..][0..header_record_size];
        std.mem.writeInt(u16, rec[0..2], plan.depth(), .big);
        std.mem.writeInt(u32, rec[2..6], if (leaves == 0) 0 else used - 1, .big); // rootNode
        std.mem.writeInt(u32, rec[6..10], plan.record_count, .big); // leafRecords
        std.mem.writeInt(u32, rec[10..14], if (leaves == 0) 0 else 1, .big); // firstLeafNode
        std.mem.writeInt(u32, rec[14..18], leaves, .big); // lastLeafNode
        std.mem.writeInt(u16, rec[18..20], @intCast(plan.node_size), .big);
        std.mem.writeInt(u16, rec[20..22], header.max_key_length, .big);
        std.mem.writeInt(u32, rec[22..26], header.total_nodes, .big);
        std.mem.writeInt(u32, rec[26..30], header.total_nodes - used, .big); // freeNodes
        std.mem.writeInt(u32, rec[32..36], header.clump_size, .big);
        rec[36] = 0; // btreeType: kHFSBTreeType
        rec[37] = header.key_compare_type;
        std.mem.writeInt(u32, rec[38..42], header.attributes, .big);

        // Map record: one bit per node, most significant bit first.
        const map_offset = descriptor_size + header_record_size + user_record_size;
        const map = node[map_offset .. node.len - 8];
        @memset(map[0 .. used / 8], 0xff);
        if (used % 8 != 0) map[used / 8] = @as(u8, 0xff) << @intCast(8 - used % 8);

        const offsets = [_]usize{ descriptor_size, descriptor_size + header_record_size, map_offset, node.len - 8 };
        for (offsets, 0..) |offset, i| {
            std.mem.writeInt(u16, node[node.len - 2 * (i + 1) ..][0..2], @intCast(offset), .big);
        }
    }
};

/// Fill nodes in order with the entries of one level. `below` is null for
/// the leaf level, where the entries are the records themselves.
fn pack(gpa: std.mem.Allocator, records: []const []const u8, below: ?[]const Node, capacity: u32) error{OutOfMemory}![]const Node {
    const entry_count: u32 = @intCast(if (below) |b| b.len else records.len);
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(gpa);

    var current: Node = .{ .first = 0, .count = 0, .first_record = 0 };
    var used: usize = 0;
    for (0..entry_count) |i| {
        const first_record: u32 = if (below) |b| b[i].first_record else @intCast(i);
        // Each entry also takes a two-byte offset at the end of the node.
        const size = 2 + if (below == null) records[i].len else recordKey(records[first_record]).len + 4;
        if (current.count != 0 and used + size > capacity) {
            try nodes.append(gpa, current);
            current.count = 0;
            used = 0;
        }
        if (current.count == 0) {
            current.first = @intCast(i);
            current.first_record = first_record;
        }
        current.count += 1;
        used += size;
    }
    try nodes.append(gpa, current);

    // TN1150: an index node has two or more children. If the last one was
    // left with a single child, give it the last child of the node before.
    // Plan.init has checked that any two entries fit in one node.
    if (below) |b| {
        const last = &nodes.items[nodes.items.len - 1];
        if (nodes.items.len > 1 and last.count == 1) {
            const prev = &nodes.items[nodes.items.len - 2];
            prev.count -= 1;
            last.first -= 1;
            last.count += 1;
            last.first_record = b[last.first].first_record;
        }
    }
    return nodes.toOwnedSlice(gpa);
}

/// What `check` found in a B-tree file.
pub const Summary = struct {
    depth: u16,
    root: u32,
    leaf_records: u32,
    leaf_nodes: u32,
    index_nodes: u32,
    total_nodes: u32,
    free_nodes: u32,
};

/// Read a B-tree file back and check the rules of TN1150: the header
/// record, the node chains of every level, key order within and across
/// nodes, pointer records, record counts and the node map. This is an
/// independent reader for the tests, and takes the key order as a
/// parameter so that the catalog can be checked with its own.
pub fn check(
    image: []const u8,
    context: anytype,
    comptime keyOrder: fn (@TypeOf(context), []const u8, []const u8) std.math.Order,
) !Summary {
    const expect = std.testing.expect;
    const expectEqual = std.testing.expectEqual;

    const node_size: usize = std.mem.readInt(u16, image[descriptor_size + 18 ..][0..2], .big);
    try expect(std.math.isPowerOfTwo(node_size) and node_size >= 512);
    try expectEqual(@as(usize, 0), image.len % node_size);

    const head = image[0..node_size];
    try expectEqual(@as(u32, 0), std.mem.readInt(u32, head[0..4], .big));
    try expectEqual(@as(u32, 0), std.mem.readInt(u32, head[4..8], .big));
    try expectEqual(@as(u8, 1), head[8]);
    try expectEqual(@as(u8, 0), head[9]);
    try expectEqual(@as(u16, 3), std.mem.readInt(u16, head[10..12], .big));
    try expectEqual(@as(u16, descriptor_size), offsetOf(head, 0));
    try expectEqual(@as(u16, descriptor_size + header_record_size), offsetOf(head, 1));
    try expectEqual(@as(u16, 248), offsetOf(head, 2));
    try expectEqual(@as(u16, @intCast(node_size - 8)), offsetOf(head, 3));

    const rec = head[descriptor_size..][0..header_record_size];
    var summary: Summary = .{
        .depth = std.mem.readInt(u16, rec[0..2], .big),
        .root = std.mem.readInt(u32, rec[2..6], .big),
        .leaf_records = std.mem.readInt(u32, rec[6..10], .big),
        .leaf_nodes = 0,
        .index_nodes = 0,
        .total_nodes = std.mem.readInt(u32, rec[22..26], .big),
        .free_nodes = std.mem.readInt(u32, rec[26..30], .big),
    };
    const first_leaf = std.mem.readInt(u32, rec[10..14], .big);
    const last_leaf = std.mem.readInt(u32, rec[14..18], .big);
    try expectEqual(image.len, @as(usize, summary.total_nodes) * node_size);

    var used: u32 = 1;
    if (summary.depth == 0) {
        try expectEqual(@as(u32, 0), summary.root);
        try expectEqual(@as(u32, 0), summary.leaf_records);
        try expectEqual(@as(u32, 0), first_leaf);
        try expectEqual(@as(u32, 0), last_leaf);
    } else {
        // Walk each level from its leftmost node, starting at the root.
        var leftmost = summary.root;
        var height = summary.depth;
        var records_seen: u32 = 0;
        while (height >= 1) : (height -= 1) {
            var number = leftmost;
            var prev: u32 = 0;
            var prev_key: ?[]const u8 = null;
            var next_leftmost: u32 = 0;
            while (number != 0) {
                try expect(number < summary.total_nodes);
                const node = image[number * node_size ..][0..node_size];
                used += 1;
                try expectEqual(prev, std.mem.readInt(u32, node[4..8], .big));
                try expectEqual(@as(u8, if (height == 1) 0xff else 0), node[8]);
                try expectEqual(@as(u8, @intCast(height)), node[9]);
                const count = std.mem.readInt(u16, node[10..12], .big);
                try expect(count >= 1);
                if (height == 1) {
                    summary.leaf_nodes += 1;
                    records_seen += count;
                    if (prev == 0) try expectEqual(first_leaf, number);
                } else {
                    summary.index_nodes += 1;
                    try expect(count >= 2);
                }
                try expectEqual(@as(u16, descriptor_size), offsetOf(node, 0));
                for (0..count) |i| {
                    const start = offsetOf(node, i);
                    const end = offsetOf(node, i + 1);
                    try expect(start < end and end <= node_size - 2 * (count + 1));
                    try expectEqual(@as(u16, 0), (end - start) % 2);
                    const record = node[start..end];
                    const key = recordKey(record);
                    if (prev_key) |p| try expectEqual(std.math.Order.lt, keyOrder(context, p, key));
                    prev_key = key;
                    if (height > 1) {
                        // A pointer record is a key and a node number, and
                        // the key is the first key of that node.
                        try expectEqual(key.len + 4, record.len);
                        const child_number = std.mem.readInt(u32, record[key.len..][0..4], .big);
                        try expect(child_number != 0 and child_number < summary.total_nodes);
                        const child = image[child_number * node_size ..][0..node_size];
                        try expectEqual(@as(u8, @intCast(height - 1)), child[9]);
                        const child_key = recordKey(child[offsetOf(child, 0)..]);
                        try std.testing.expectEqualSlices(u8, key, child_key);
                        if (prev == 0 and i == 0) next_leftmost = child_number;
                    }
                }
                // Free space is zero.
                for (node[offsetOf(node, count) .. node_size - 2 * (count + 1)]) |b| try expectEqual(@as(u8, 0), b);
                prev = number;
                number = std.mem.readInt(u32, node[0..4], .big);
            }
            if (height == 1) try expectEqual(last_leaf, prev);
            leftmost = next_leftmost;
        }
        try expectEqual(summary.leaf_records, records_seen);
    }

    // The node map marks exactly the used nodes, which are contiguous.
    try expectEqual(summary.total_nodes - used, summary.free_nodes);
    const map = head[248 .. node_size - 8];
    for (0..map.len * 8) |bit| {
        const set = map[bit / 8] & (@as(u8, 0x80) >> @intCast(bit % 8)) != 0;
        try expectEqual(bit < used, set);
    }
    for (image[@as(usize, used) * node_size ..]) |b| try expectEqual(@as(u8, 0), b);
    return summary;
}

/// The offset of record `i` of a node, from the list at the node's end.
fn offsetOf(node: []const u8, i: usize) u16 {
    return std.mem.readInt(u16, node[node.len - 2 * (i + 1) ..][0..2], .big);
}

const testing = std.testing;

/// Test records: a four-byte big-endian key and `data_len` bytes of data.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    records: [][]u8,

    fn init(count: u32, data_len: usize) !Fixture {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const records = try a.alloc([]u8, count);
        for (records, 0..) |*record, i| {
            record.* = try a.alloc(u8, 6 + data_len);
            std.mem.writeInt(u16, record.*[0..2], 4, .big);
            std.mem.writeInt(u32, record.*[2..6], @intCast(i * 3 + 1), .big);
            @memset(record.*[6..], @truncate(i));
        }
        return .{ .arena = arena, .records = records };
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
    }

    fn build(f: *Fixture, node_size: u32, extra_nodes: u32) ![]u8 {
        const plan = try Plan.init(testing.allocator, f.records, node_size);
        defer plan.deinit(testing.allocator);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        try plan.write(&out.writer, f.records, .{
            .total_nodes = plan.usedNodes() + extra_nodes,
            .max_key_length = 4,
            .clump_size = node_size,
            .attributes = big_keys_mask | variable_index_keys_mask,
        });
        return out.toOwnedSlice();
    }
};

fn bytewise(_: void, a: []const u8, b: []const u8) std.math.Order {
    return std.mem.order(u8, a, b);
}

test "an empty tree is a header node with no root" {
    var f = try Fixture.init(0, 0);
    defer f.deinit();
    const plan = try Plan.init(testing.allocator, f.records, 512);
    defer plan.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), plan.usedNodes());

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try plan.write(&out.writer, f.records, .{
        .total_nodes = 1,
        .max_key_length = 10,
        .clump_size = 0x1000,
        .attributes = big_keys_mask,
    });
    const image = out.written();

    var want: [512]u8 = @splat(0);
    // BTNodeDescriptor: kind 1 (header), height 0, three records.
    want[8] = 1;
    want[11] = 3;
    // BTHeaderRec, from offset 14. Depth, root, leaf records and both leaf
    // links are zero.
    want[14 + 18] = 0x02; // nodeSize 512
    want[14 + 21] = 10; // maxKeyLength
    want[14 + 25] = 1; // totalNodes
    want[14 + 34] = 0x10; // clumpSize 0x1000
    want[14 + 41] = 0x02; // attributes: kBTBigKeysMask
    // Map record at 248: node 0 is in use.
    want[248] = 0x80;
    // Record offsets, last record first: free space, map, user data, header.
    @memcpy(want[504..512], &[_]u8{ 0x01, 0xf8, 0x00, 0xf8, 0x00, 0x78, 0x00, 0x0e });
    try testing.expectEqualSlices(u8, &want, image);

    const summary = try check(image, {}, bytewise);
    try testing.expectEqual(@as(u16, 0), summary.depth);
}

test "a few records make a single leaf that is also the root" {
    var f = try Fixture.init(3, 2);
    defer f.deinit();
    const image = try f.build(512, 0);
    defer testing.allocator.free(image);
    try testing.expectEqual(@as(usize, 1024), image.len);

    // Header record: depth 1, root 1, three leaf records, first and last
    // leaf 1, two nodes and none free.
    try testing.expectEqualSlices(u8, &[_]u8{
        0x00, 0x01, // treeDepth
        0x00, 0x00, 0x00, 0x01, // rootNode
        0x00, 0x00, 0x00, 0x03, // leafRecords
        0x00, 0x00, 0x00, 0x01, // firstLeafNode
        0x00, 0x00, 0x00, 0x01, // lastLeafNode
        0x02, 0x00, // nodeSize
        0x00, 0x04, // maxKeyLength
        0x00, 0x00, 0x00, 0x02, // totalNodes
        0x00, 0x00, 0x00, 0x00, // freeNodes
    }, image[14..44]);
    try testing.expectEqual(@as(u8, 0xc0), image[248]);

    // The leaf: no links, kind -1, height 1, three records of eight bytes.
    const leaf = image[512..];
    try testing.expectEqualSlices(u8, &[_]u8{
        0, 0, 0, 0, 0, 0, 0, 0, 0xff, 1, 0, 3, 0, 0, // descriptor
        0, 4, 0, 0, 0, 1, 0, 0, // key 1, data 00 00
        0, 4, 0, 0, 0, 4, 1, 1, // key 4, data 01 01
        0, 4, 0, 0, 0, 7, 2, 2, // key 7, data 02 02
    }, leaf[0..38]);
    for (leaf[38..504]) |b| try testing.expectEqual(@as(u8, 0), b);
    // Offsets: free space at 38, then records at 30, 22 and 14.
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 38, 0, 30, 0, 22, 0, 14 }, leaf[504..512]);

    const summary = try check(image, {}, bytewise);
    try testing.expectEqual(@as(u32, 1), summary.root);
    try testing.expectEqual(@as(u32, 1), summary.leaf_nodes);
}

test "records that overflow a leaf split across leaves under one index node" {
    // A 512-byte node holds 496 bytes of records and offsets. Each record
    // takes 6 + 34 + 2 = 42 bytes, so eleven fit in a leaf.
    var f = try Fixture.init(100, 34);
    defer f.deinit();
    const image = try f.build(512, 0);
    defer testing.allocator.free(image);

    const summary = try check(image, {}, bytewise);
    try testing.expectEqual(@as(u16, 2), summary.depth);
    try testing.expectEqual(@as(u32, 100), summary.leaf_records);
    try testing.expectEqual(@as(u32, 10), summary.leaf_nodes); // ceil(100 / 11)
    try testing.expectEqual(@as(u32, 1), summary.index_nodes);
    try testing.expectEqual(@as(u32, 11), summary.root); // the last used node
    try testing.expectEqual(@as(u32, 12), summary.total_nodes);

    // The root's second pointer record: the first key of leaf 2, which is
    // record 11 with key 34, then node number 2.
    const root = image[11 * 512 ..][0..512];
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 4, 0, 0, 0, 34, 0, 0, 0, 2 }, root[24..34]);
    // Leaves are chained in order: leaf 1 points on to leaf 2 and back to
    // nothing.
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 2, 0, 0, 0, 0 }, image[512..520]);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 3, 0, 0, 0, 1 }, image[1024..1032]);
}

test "a large tree grows a second index level" {
    // Eleven records per leaf, and 496 / (6 + 4 + 2) = 41 pointer records
    // per index node. 5000 records need 455 leaves, 12 index nodes and a
    // root above them.
    var f = try Fixture.init(5000, 34);
    defer f.deinit();
    const image = try f.build(512, 0);
    defer testing.allocator.free(image);

    const summary = try check(image, {}, bytewise);
    try testing.expectEqual(@as(u16, 3), summary.depth);
    try testing.expectEqual(@as(u32, 5000), summary.leaf_records);
    try testing.expectEqual(@as(u32, 455), summary.leaf_nodes);
    try testing.expectEqual(@as(u32, 13), summary.index_nodes);
    try testing.expectEqual(@as(u32, 468), summary.root);
}

test "the last index node never has a single child" {
    // 42 leaves: the first index node would take 41 and leave one over.
    var f = try Fixture.init(42 * 11, 34);
    defer f.deinit();
    const image = try f.build(512, 0);
    defer testing.allocator.free(image);

    const summary = try check(image, {}, bytewise);
    try testing.expectEqual(@as(u32, 42), summary.leaf_nodes);
    try testing.expectEqual(@as(u32, 3), summary.index_nodes);
    // Index nodes 43 and 44 hold 40 and 2 pointer records.
    try testing.expectEqual(@as(u16, 40), std.mem.readInt(u16, image[43 * 512 + 10 ..][0..2], .big));
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, image[44 * 512 + 10 ..][0..2], .big));
}

test "free nodes are zero, counted and left out of the map" {
    var f = try Fixture.init(100, 34);
    defer f.deinit();
    const image = try f.build(512, 5);
    defer testing.allocator.free(image);

    const summary = try check(image, {}, bytewise);
    try testing.expectEqual(@as(u32, 17), summary.total_nodes);
    try testing.expectEqual(@as(u32, 5), summary.free_nodes);
    // Twelve nodes in use: 0xff, then the top four bits.
    try testing.expectEqualSlices(u8, &[_]u8{ 0xff, 0xf0, 0x00 }, image[248..251]);
}

test "data may change between planning and writing" {
    var f = try Fixture.init(30, 34);
    defer f.deinit();
    const plan = try Plan.init(testing.allocator, f.records, 512);
    defer plan.deinit(testing.allocator);
    @memset(f.records[12][6..], 0xee);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try plan.write(&out.writer, f.records, .{
        .total_nodes = plan.usedNodes(),
        .max_key_length = 4,
        .clump_size = 512,
        .attributes = big_keys_mask | variable_index_keys_mask,
    });
    // Record 12 is the second record of leaf 2.
    try testing.expectEqualSlices(u8, f.records[12], out.written()[2 * 512 + 14 + 40 ..][0..40]);
}

test "rejects records that cannot share a node" {
    var f = try Fixture.init(2, 300);
    defer f.deinit();
    try testing.expectError(error.RecordTooLarge, Plan.init(testing.allocator, f.records, 512));
}

test "rejects malformed records" {
    const odd = [_]u8{ 0, 4, 0, 0, 0, 1, 9 };
    try testing.expectError(error.InvalidRecord, Plan.init(testing.allocator, &.{&odd}, 512));
    const short_key = [_]u8{ 0, 8, 0, 0, 0, 1 };
    try testing.expectError(error.InvalidRecord, Plan.init(testing.allocator, &.{&short_key}, 512));
}

test "rejects a tree too large for the header node's map" {
    // A 512-byte header node maps (512 - 256) * 8 = 2048 nodes.
    var f = try Fixture.init(2048 * 11, 34);
    defer f.deinit();
    try testing.expectError(error.TooManyNodes, Plan.init(testing.allocator, f.records, 512));
}

test "planning frees everything when allocation fails" {
    var f = try Fixture.init(600, 34);
    defer f.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, planOnce, .{f.records});
}

fn planOnce(gpa: std.mem.Allocator, records: []const []const u8) !void {
    const plan = try Plan.init(gpa, records, 512);
    plan.deinit(gpa);
}
