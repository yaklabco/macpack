// SPDX-License-Identifier: Apache-2.0

//! Zip archives: a streaming writer for app bundles.
//!
//! The layout follows PKWARE's APPNOTE.TXT. Each entry is a local file
//! header that carries the CRC-32 and both sizes, then the entry data. No
//! data descriptors follow, since the sizes are known up front. `finish`
//! writes the central directory and the end of central directory record.
//!
//! Every entry records its Unix file type and permission bits in the
//! external attributes, with "version made by" set to Unix. That is how
//! `ditto`, Archive Utility, `unzip` and `7z` know to restore executables
//! and symlinks. A symlink's data is its target path.
//!
//! Output is deterministic: every entry gets the same timestamp, the
//! 1980-01-01 00:00 MS-DOS epoch unless `Options.timestamp` says otherwise,
//! and no extra fields carry host-specific data such as owners.
//!
//! zip64 is not supported. An archive that would need it, with 65,535 or
//! more entries or any size or offset of 4 GiB or more, is rejected with
//! `error.TooManyEntries` or `error.TooLarge`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Crc32 = std.hash.Crc32;
const flate = std.compress.flate;

pub const Error = error{
    /// A name is empty or absolute, has an empty, `.` or `..` segment,
    /// contains a backslash or NUL byte, or is not valid UTF-8.
    InvalidName,
    /// A name is longer than 65,535 bytes.
    NameTooLong,
    /// Two entries have the same path.
    DuplicateName,
    /// A symlink target is empty or contains a NUL byte.
    InvalidSymlinkTarget,
    /// The archive would hold more than `max_entries` entries.
    TooManyEntries,
    /// An entry, or the archive itself, would reach 4 GiB.
    TooLarge,
    /// The timestamp is outside what MS-DOS time can hold.
    InvalidTimestamp,
};

/// The most entries an archive can hold without zip64. The end record
/// stores the count in 16 bits, and 0xffff means "see the zip64 record".
pub const max_entries = std.math.maxInt(u16) - 1;

/// Unix permission bits, such as 0o755.
pub const Mode = u12;

/// A modification time, in the extracting machine's local time, as zip
/// stores it. MS-DOS time counts seconds in steps of two, so odd seconds
/// round down.
pub const Timestamp = struct {
    year: u16 = 1980,
    month: u8 = 1,
    day: u8 = 1,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,

    /// 1980-01-01 00:00, the earliest time zip can store.
    pub const dos_epoch: Timestamp = .{};

    /// The UTC calendar time of `seconds` since the Unix epoch, such as
    /// `SOURCE_DATE_EPOCH`. Fails for times before 1980 or after 2107.
    pub fn fromEpochSeconds(seconds: u64) error{InvalidTimestamp}!Timestamp {
        const first = 315532800; // 1980-01-01 00:00:00 UTC
        const end = 4354819200; // 2108-01-01 00:00:00 UTC
        if (seconds < first or seconds >= end) return error.InvalidTimestamp;
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
        const year_day = epoch.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const day_seconds = epoch.getDaySeconds();
        return .{
            .year = year_day.year,
            .month = month_day.month.numeric(),
            .day = @as(u8, month_day.day_index) + 1,
            .hour = day_seconds.getHoursIntoDay(),
            .minute = day_seconds.getMinutesIntoHour(),
            .second = day_seconds.getSecondsIntoMinute(),
        };
    }

    const Dos = struct { time: u16, date: u16 };

    fn toDos(t: Timestamp) Error!Dos {
        if (t.year < 1980 or t.year > 2107) return error.InvalidTimestamp;
        if (t.month < 1 or t.month > 12) return error.InvalidTimestamp;
        const days = std.time.epoch.getDaysInMonth(t.year, @fromBackingInt(@intCast(t.month)));
        if (t.day < 1 or t.day > days) return error.InvalidTimestamp;
        if (t.hour > 23 or t.minute > 59 or t.second > 59) return error.InvalidTimestamp;
        return .{
            .time = @as(u16, t.hour) << 11 | @as(u16, t.minute) << 5 | t.second / 2,
            .date = (t.year - 1980) << 9 | @as(u16, t.month) << 5 | t.day,
        };
    }
};

pub const Options = struct {
    /// The modification time of every entry.
    timestamp: Timestamp = .dos_epoch,
};

pub const Compression = enum {
    /// Store the data as is.
    store,
    /// Deflate the data, unless that would not make it smaller.
    deflate,
};

pub const FileOptions = struct {
    mode: Mode = 0o644,
    compression: Compression = .deflate,
};

pub const DirectoryOptions = struct {
    mode: Mode = 0o755,
};

pub const SymlinkOptions = struct {
    mode: Mode = 0o755,
};

pub const AddError = Error || Allocator.Error || std.Io.Writer.Error;

/// The errors `Writer.addTree` can return.
pub const TreeError = AddError || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error ||
    std.Io.Dir.StatFileError || std.Io.Dir.ReadLinkError || std.Io.Dir.ReadFileAllocError ||
    error{
        /// The tree holds something other than a file, directory or symlink.
        UnsupportedFileKind,
    };

/// Writes a zip archive to a `std.Io.Writer`, one entry at a time.
///
/// Call `finish` after the last entry, then flush the output writer. If an
/// add fails with a validation error, nothing was written and the archive
/// can continue. If writing to the output fails, the archive is broken.
pub const Writer = struct {
    gpa: Allocator,
    out: *std.Io.Writer,
    dos: Timestamp.Dos,
    /// Bytes written to `out` so far.
    offset: u64 = 0,
    entries: std.ArrayList(Entry) = .empty,
    /// Every entry's path without a trailing slash, to catch duplicates.
    /// The keys point into `entries`.
    paths: std.StringHashMapUnmanaged(void) = .empty,

    const Entry = struct {
        /// Owned. Directory names end in a slash.
        name: []const u8,
        method: Method,
        crc32: u32,
        compressed_size: u32,
        uncompressed_size: u32,
        external_attributes: u32,
        local_header_offset: u32,
    };

    pub fn init(gpa: Allocator, out: *std.Io.Writer, options: Options) Error!Writer {
        return .{ .gpa = gpa, .out = out, .dos = try options.timestamp.toDos() };
    }

    pub fn deinit(w: *Writer) void {
        for (w.entries.items) |e| w.gpa.free(e.name);
        w.entries.deinit(w.gpa);
        w.paths.deinit(w.gpa);
        w.* = undefined;
    }

    /// Add a regular file holding `data`.
    pub fn addFile(w: *Writer, name: []const u8, data: []const u8, options: FileOptions) AddError!void {
        return w.addEntry(name, .file, options.mode, data, options.compression);
    }

    /// Add a directory. A trailing slash on `name` is optional.
    pub fn addDirectory(w: *Writer, name: []const u8, options: DirectoryOptions) AddError!void {
        const path = if (std.mem.endsWith(u8, name, "/")) name[0 .. name.len - 1] else name;
        return w.addEntry(path, .directory, options.mode, "", .store);
    }

    /// Add a symlink that points at `target`. The target is stored as the
    /// entry's data, uncompressed, as extractors expect.
    pub fn addSymlink(w: *Writer, name: []const u8, target: []const u8, options: SymlinkOptions) AddError!void {
        if (target.len == 0 or std.mem.findScalar(u8, target, 0) != null) return error.InvalidSymlinkTarget;
        return w.addEntry(name, .symlink, options.mode, target, .store);
    }

    const Kind = enum {
        file,
        directory,
        symlink,

        /// The S_IFMT bits of a Unix mode.
        fn typeBits(k: Kind) u32 {
            return switch (k) {
                .file => 0o100000,
                .directory => 0o040000,
                .symlink => 0o120000,
            };
        }
    };

    /// Check everything, then write the local header and data. `path` has
    /// no trailing slash.
    fn addEntry(w: *Writer, path: []const u8, kind: Kind, mode: Mode, data: []const u8, compression: Compression) AddError!void {
        try validateName(path);
        const name_len = path.len + @intFromBool(kind == .directory);
        if (name_len > std.math.maxInt(u16)) return error.NameTooLong;
        if (w.paths.contains(path)) return error.DuplicateName;
        if (w.entries.items.len >= max_entries) return error.TooManyEntries;
        if (data.len >= zip64_limit) return error.TooLarge;

        const deflated: ?[]u8 = if (compression == .deflate and data.len > 0) try deflate(w.gpa, data) else null;
        defer if (deflated) |d| w.gpa.free(d);
        const method: Method = if (deflated != null and deflated.?.len < data.len) .deflate else .store;
        const stored = if (method == .deflate) deflated.? else data;

        // The whole entry has to end below 4 GiB, so that whatever comes
        // next, another entry or the central directory, has an offset that
        // fits too.
        if (w.offset + local_header_len + name_len + stored.len >= zip64_limit) return error.TooLarge;

        // Once the entry is in `entries`, `deinit` owns its name.
        const entry: Entry = entry: {
            const name = try w.gpa.alloc(u8, name_len);
            errdefer w.gpa.free(name);
            @memcpy(name[0..path.len], path);
            if (kind == .directory) name[path.len] = '/';
            try w.entries.ensureUnusedCapacity(w.gpa, 1);
            try w.paths.putNoClobber(w.gpa, name[0..path.len], {});

            const msdos_directory: u32 = 0x10;
            break :entry .{
                .name = name,
                .method = method,
                .crc32 = Crc32.hash(data),
                .compressed_size = @intCast(stored.len),
                .uncompressed_size = @intCast(data.len),
                .external_attributes = (kind.typeBits() | mode) << 16 |
                    if (kind == .directory) msdos_directory else 0,
                .local_header_offset = @intCast(w.offset),
            };
        };
        w.entries.appendAssumeCapacity(entry);

        const out = w.out;
        try out.writeInt(u32, 0x04034b50, .little);
        try w.writeCommonFields(entry);
        try out.writeInt(u16, 0, .little); // extra field length
        try out.writeAll(entry.name);
        try out.writeAll(stored);
        w.offset += local_header_len + name_len + stored.len;
    }

    /// The fields from "version needed to extract" to "extra field length",
    /// which the local and central headers share.
    fn writeCommonFields(w: *Writer, e: Entry) std.Io.Writer.Error!void {
        const out = w.out;
        try out.writeInt(u16, version_needed, .little);
        try out.writeInt(u16, flag_utf8, .little);
        try out.writeInt(u16, @backingInt(e.method), .little);
        try out.writeInt(u16, w.dos.time, .little);
        try out.writeInt(u16, w.dos.date, .little);
        try out.writeInt(u32, e.crc32, .little);
        try out.writeInt(u32, e.compressed_size, .little);
        try out.writeInt(u32, e.uncompressed_size, .little);
        try out.writeInt(u16, @intCast(e.name.len), .little);
    }

    /// Add the tree at `sub_path` in `dir`, with every entry's name under
    /// `prefix`. An empty prefix puts the tree's contents at the top level.
    /// Otherwise the prefix itself is added as a directory first.
    ///
    /// Each directory's entries are added in byte order of their names,
    /// with a directory's contents right after it. Symlinks are stored as
    /// symlinks and never followed. Permissions are normalized so the
    /// archive does not depend on the host's umask: 0o755 for directories,
    /// symlinks and files with any execute bit, 0o644 for other files.
    /// Files are deflated when that makes them smaller.
    pub fn addTree(w: *Writer, io: std.Io, dir: std.Io.Dir, sub_path: []const u8, prefix: []const u8) TreeError!void {
        var root = try dir.openDir(io, sub_path, .{ .iterate = true });
        defer root.close(io);

        var path: std.ArrayList(u8) = .empty;
        defer path.deinit(w.gpa);
        const trimmed = std.mem.trimEnd(u8, prefix, "/");
        if (trimmed.len > 0) {
            try w.addDirectory(trimmed, .{});
            try path.appendSlice(w.gpa, trimmed);
        }
        try w.addTreeDir(io, root, &path);
    }

    /// Add the contents of `dir`, whose archive path is `path`.
    fn addTreeDir(w: *Writer, io: std.Io, dir: std.Io.Dir, path: *std.ArrayList(u8)) TreeError!void {
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| w.gpa.free(n);
            names.deinit(w.gpa);
        }
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            try names.ensureUnusedCapacity(w.gpa, 1);
            names.appendAssumeCapacity(try w.gpa.dupe(u8, entry.name));
        }
        std.mem.sort([]u8, names.items, {}, lessThanBytes);

        for (names.items) |name| {
            const parent_len = path.items.len;
            defer path.shrinkRetainingCapacity(parent_len);
            if (parent_len > 0) try path.append(w.gpa, '/');
            try path.appendSlice(w.gpa, name);

            const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
            switch (stat.kind) {
                .directory => {
                    try w.addDirectory(path.items, .{});
                    var sub = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
                    defer sub.close(io);
                    try w.addTreeDir(io, sub, path);
                },
                .sym_link => {
                    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const len = try dir.readLink(io, name, &buf);
                    try w.addSymlink(path.items, buf[0..len], .{});
                },
                .file => {
                    const data = dir.readFileAlloc(io, name, w.gpa, .limited(zip64_limit)) catch |err| switch (err) {
                        error.StreamTooLong => return error.TooLarge,
                        else => |e| return e,
                    };
                    defer w.gpa.free(data);
                    try w.addFile(path.items, data, .{ .mode = if (isExecutable(stat)) 0o755 else 0o644 });
                },
                else => return error.UnsupportedFileKind,
            }
        }
    }

    /// Write the central directory and end record. Flushing the output
    /// writer is left to the caller.
    pub fn finish(w: *Writer) (Error || std.Io.Writer.Error)!void {
        const cd_offset = w.offset;
        var cd_size: u64 = 0;
        for (w.entries.items) |e| cd_size += central_header_len + e.name.len;
        if (cd_offset >= zip64_limit or cd_size >= zip64_limit) return error.TooLarge;

        const out = w.out;
        for (w.entries.items) |e| {
            try out.writeInt(u32, 0x02014b50, .little);
            try out.writeInt(u16, version_made_by, .little);
            try w.writeCommonFields(e);
            try out.writeInt(u16, 0, .little); // extra field length
            try out.writeInt(u16, 0, .little); // comment length
            try out.writeInt(u16, 0, .little); // disk number start
            try out.writeInt(u16, 0, .little); // internal attributes
            try out.writeInt(u32, e.external_attributes, .little);
            try out.writeInt(u32, e.local_header_offset, .little);
            try out.writeAll(e.name);
        }

        const count: u16 = @intCast(w.entries.items.len);
        try out.writeInt(u32, 0x06054b50, .little);
        try out.writeInt(u16, 0, .little); // this disk
        try out.writeInt(u16, 0, .little); // disk with the central directory
        try out.writeInt(u16, count, .little); // entries on this disk
        try out.writeInt(u16, count, .little); // entries in total
        try out.writeInt(u32, @intCast(cd_size), .little);
        try out.writeInt(u32, @intCast(cd_offset), .little);
        try out.writeInt(u16, 0, .little); // comment length
        w.offset += cd_size + end_record_len;
    }
};

const Method = enum(u16) { store = 0, deflate = 8 };

/// Sizes and offsets must stay below this. 0xffffffff in a header field
/// means "see the zip64 extra field".
const zip64_limit = std.math.maxInt(u32);

const local_header_len = 30;
const central_header_len = 46;
const end_record_len = 22;

/// 2.0: deflate and directories.
const version_needed = 20;
/// The upper byte says the external attributes hold a Unix mode.
const version_made_by = 3 << 8 | version_needed;
/// General purpose bit 11: names are UTF-8.
const flag_utf8 = 1 << 11;

/// Reject names that are empty, absolute or escape the extraction
/// directory, and names with segments that extractors treat differently.
fn validateName(path: []const u8) error{InvalidName}!void {
    if (path.len == 0 or path[0] == '/') return error.InvalidName;
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidName;
    // Backslashes are separators on Windows, and C strings end at NUL.
    if (std.mem.findAny(u8, path, "\\\x00") != null) return error.InvalidName;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) {
            return error.InvalidName;
        }
    }
}

/// Raw deflate, as zip method 8 stores it. The caller owns the result.
fn deflate(gpa: Allocator, data: []const u8) Allocator.Error![]u8 {
    // The compressor needs an output buffer of more than 8 bytes.
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, @max(64, data.len / 2));
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    // About 224 KiB, too big for the stack.
    const compress = try gpa.create(flate.Compress);
    defer gpa.destroy(compress);

    // The only output errors come from the allocating writer running out of memory.
    compress.* = flate.Compress.init(&out.writer, window, .raw, .default) catch return error.OutOfMemory;
    compress.writer.writeAll(data) catch return error.OutOfMemory;
    compress.finish() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn lessThanBytes(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn isExecutable(stat: std.Io.File.Stat) bool {
    if (!std.Io.File.Permissions.has_executable_bit) return false;
    return stat.permissions.toMode() & 0o111 != 0;
}

const testing = std.testing;

/// `s` repeated `n` times, known at compile time.
inline fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return &struct {
        const value: [s.len * n]u8 = v: {
            @setEvalBranchQuota(10 * n);
            var buf: [s.len * n]u8 = undefined;
            for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
            break :v buf;
        };
    }.value;
}

/// Build an archive in memory with `build`, which takes a `*Writer`.
fn zipAlloc(options: Options, build: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    var w: Writer = try .init(testing.allocator, &out.writer, options);
    defer w.deinit();
    try build(&w);
    try w.finish();
    return out.toOwnedSlice();
}

fn readLe(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

/// One central directory record, as a test reads it back.
const Record = struct {
    version_made_by: u16,
    flags: u16,
    method: u16,
    time: u16,
    date: u16,
    crc32: u32,
    compressed_size: u32,
    uncompressed_size: u32,
    external_attributes: u32,
    local_header_offset: u32,
    name: []const u8,

    fn unixMode(r: Record) u32 {
        return r.external_attributes >> 16;
    }

    /// The entry's data as stored, which is the plain data for stored entries.
    fn storedData(r: Record, zip: []const u8) []const u8 {
        const o = r.local_header_offset;
        const start = o + 30 + readLe(u16, zip, o + 26) + readLe(u16, zip, o + 28);
        return zip[start..][0..r.compressed_size];
    }
};

/// Parse the central directory. Fails the test if the end record or any
/// record is malformed.
fn readCentralDirectory(zip: []const u8, buf: []Record) ![]Record {
    try testing.expect(zip.len >= 22);
    const end = zip[zip.len - 22 ..];
    try testing.expectEqual(@as(u32, 0x06054b50), readLe(u32, end, 0));
    const count = readLe(u16, end, 10);
    try testing.expectEqual(count, readLe(u16, end, 8));
    const cd_size = readLe(u32, end, 12);
    const cd_offset = readLe(u32, end, 16);
    try testing.expectEqual(zip.len - 22, cd_offset + cd_size);

    var pos: usize = cd_offset;
    for (buf[0..count]) |*r| {
        try testing.expectEqual(@as(u32, 0x02014b50), readLe(u32, zip, pos));
        const name_len = readLe(u16, zip, pos + 28);
        r.* = .{
            .version_made_by = readLe(u16, zip, pos + 4),
            .flags = readLe(u16, zip, pos + 8),
            .method = readLe(u16, zip, pos + 10),
            .time = readLe(u16, zip, pos + 12),
            .date = readLe(u16, zip, pos + 14),
            .crc32 = readLe(u32, zip, pos + 16),
            .compressed_size = readLe(u32, zip, pos + 20),
            .uncompressed_size = readLe(u32, zip, pos + 24),
            .external_attributes = readLe(u32, zip, pos + 38),
            .local_header_offset = readLe(u32, zip, pos + 42),
            .name = zip[pos + 46 ..][0..name_len],
        };
        pos += 46 + name_len + readLe(u16, zip, pos + 30) + readLe(u16, zip, pos + 32);
    }
    try testing.expectEqual(@as(usize, cd_offset + cd_size), pos);
    return buf[0..count];
}

test "an empty archive is only an end record" {
    const zip = try zipAlloc(.{}, struct {
        fn f(_: *Writer) !void {}
    }.f);
    defer testing.allocator.free(zip);
    try testing.expectEqualSlices(u8, &.{
        'P', 'K', 5, 6, // end of central directory signature
        0, 0, // this disk
        0, 0, // disk with the central directory
        0, 0, // entries on this disk
        0, 0, // entries in total
        0, 0, 0, 0, // central directory size
        0, 0, 0, 0, // central directory offset
        0, 0, // comment length
    }, zip);
}

test "a stored file, byte for byte" {
    const zip = try zipAlloc(.{}, struct {
        fn f(w: *Writer) !void {
            try w.addFile("a.txt", "hi\n", .{ .compression = .store });
        }
    }.f);
    defer testing.allocator.free(zip);
    try testing.expectEqualSlices(u8, &(.{
        'P', 'K', 3, 4, // local file header signature
        20, 0, // version needed to extract: 2.0
        0x00, 0x08, // flags: bit 11, UTF-8 names
        0, 0, // method: stored
        0x00, 0x00, // time: 00:00:00
        0x21, 0x00, // date: 1980-01-01
        0x7a, 0x7a, 0x6f, 0xed, // CRC-32 of "hi\n"
        3, 0, 0, 0, // compressed size
        3, 0, 0, 0, // uncompressed size
        5, 0, // name length
        0, 0, // extra field length
    } ++ "a.txt".* ++ "hi\n".* ++ .{
        'P', 'K', 1, 2, // central directory header signature
        20, 3, // version made by: 2.0, Unix
        20, 0, // version needed to extract
        0x00, 0x08, // flags
        0, 0, // method
        0x00, 0x00, // time
        0x21, 0x00, // date
        0x7a, 0x7a, 0x6f, 0xed, // CRC-32
        3, 0, 0, 0, // compressed size
        3, 0, 0, 0, // uncompressed size
        5, 0, // name length
        0, 0, // extra field length
        0, 0, // comment length
        0, 0, // disk number start
        0, 0, // internal attributes
        0x00, 0x00, 0xa4, 0x81, // external attributes: 0o100644 << 16
        0, 0, 0, 0, // local header offset
    } ++ "a.txt".* ++ .{
        'P', 'K', 5, 6, // end of central directory signature
        0, 0, // this disk
        0, 0, // disk with the central directory
        1, 0, // entries on this disk
        1, 0, // entries in total
        51, 0, 0, 0, // central directory size: 46 + 5
        38, 0, 0, 0, // central directory offset: 30 + 5 + 3
        0, 0, // comment length
    }), zip);
}

test "a directory gets a trailing slash, no data and the MS-DOS directory bit" {
    const zip = try zipAlloc(.{}, struct {
        fn f(w: *Writer) !void {
            try w.addDirectory("Contents", .{});
            try w.addDirectory("Contents/MacOS/", .{ .mode = 0o700 });
        }
    }.f);
    defer testing.allocator.free(zip);
    try testing.expectEqualSlices(u8, &(.{
        'P', 'K', 3, 4, // local file header signature
        20, 0, // version needed to extract
        0x00, 0x08, // flags: UTF-8
        0, 0, // method: stored
        0x00, 0x00, // time
        0x21, 0x00, // date
        0, 0, 0, 0, // CRC-32 of nothing
        0, 0, 0, 0, // compressed size
        0, 0, 0, 0, // uncompressed size
        9, 0, // name length
        0, 0, // extra field length
    } ++ "Contents/".*), zip[0..39]);

    var buf: [2]Record = undefined;
    const records = try readCentralDirectory(zip, &buf);
    try testing.expectEqualStrings("Contents/", records[0].name);
    try testing.expectEqual(@as(u32, 0o40755 << 16 | 0x10), records[0].external_attributes);
    try testing.expectEqualStrings("Contents/MacOS/", records[1].name);
    try testing.expectEqual(@as(u32, 0o40700 << 16 | 0x10), records[1].external_attributes);
    try testing.expectEqual(@as(u32, 39), records[1].local_header_offset);
}

test "a symlink stores its target as data, uncompressed" {
    const target = repeat("Versions/Current/Framework", 4); // compressible, but still stored
    const zip = try zipAlloc(.{}, struct {
        fn f(w: *Writer) !void {
            try w.addSymlink("Kit.framework/Kit", target, .{});
        }
    }.f);
    defer testing.allocator.free(zip);
    var buf: [1]Record = undefined;
    const r = (try readCentralDirectory(zip, &buf))[0];
    try testing.expectEqual(@as(u32, 0o120755), r.unixMode());
    try testing.expectEqual(@as(u16, 0), r.method);
    try testing.expectEqual(Crc32.hash(target), r.crc32);
    try testing.expectEqualStrings(target, r.storedData(zip));
}

test "every entry is marked UTF-8 and made on Unix" {
    const zip = try zipAlloc(.{}, struct {
        fn f(w: *Writer) !void {
            try w.addDirectory("Résumé", .{});
            try w.addFile("Résumé/日本語.txt", "x", .{});
            try w.addSymlink("link", "Résumé", .{});
        }
    }.f);
    defer testing.allocator.free(zip);
    var buf: [3]Record = undefined;
    const records = try readCentralDirectory(zip, &buf);
    try testing.expectEqualStrings("Résumé/日本語.txt", records[1].name);
    for (records) |r| {
        try testing.expectEqual(@as(u16, 0x0800), r.flags);
        try testing.expectEqual(@as(u16, 3), r.version_made_by >> 8);
        // The local header carries the same flags.
        try testing.expectEqual(@as(u16, 0x0800), readLe(u16, zip, r.local_header_offset + 6));
    }
}

test "deflate is used when it makes data smaller, and not otherwise" {
    const zip = try zipAlloc(.{}, struct {
        fn f(w: *Writer) !void {
            try w.addFile("big", repeat("abcdefgh", 512), .{});
            try w.addFile("tiny", "x", .{});
            try w.addFile("empty", "", .{});
            try w.addFile("forced", repeat("abcdefgh", 512), .{ .compression = .store });
        }
    }.f);
    defer testing.allocator.free(zip);
    var buf: [4]Record = undefined;
    const records = try readCentralDirectory(zip, &buf);
    try testing.expectEqual(@as(u16, 8), records[0].method);
    try testing.expect(records[0].compressed_size < 4096);
    try testing.expectEqual(@as(u32, 4096), records[0].uncompressed_size);
    for (records[1..]) |r| {
        try testing.expectEqual(@as(u16, 0), r.method);
        try testing.expectEqual(r.uncompressed_size, r.compressed_size);
    }
}

test "files keep their permission bits" {
    const zip = try zipAlloc(.{}, struct {
        fn f(w: *Writer) !void {
            try w.addFile("tool", "#!/bin/sh\n", .{ .mode = 0o755 });
            try w.addFile("data", "1", .{});
        }
    }.f);
    defer testing.allocator.free(zip);
    var buf: [2]Record = undefined;
    const records = try readCentralDirectory(zip, &buf);
    try testing.expectEqual(@as(u32, 0o100755), records[0].unixMode());
    try testing.expectEqual(@as(u32, 0o100644), records[1].unixMode());
}

test "the timestamp option sets every entry's time and date" {
    const zip = try zipAlloc(.{ .timestamp = .{
        .year = 2026,
        .month = 12,
        .day = 2,
        .hour = 13,
        .minute = 45,
        .second = 31,
    } }, struct {
        fn f(w: *Writer) !void {
            try w.addFile("a", "a", .{});
            try w.addDirectory("d", .{});
        }
    }.f);
    defer testing.allocator.free(zip);
    var buf: [2]Record = undefined;
    for (try readCentralDirectory(zip, &buf)) |r| {
        // 13 << 11 | 45 << 5 | 31 / 2
        try testing.expectEqual(@as(u16, 0x6daf), r.time);
        // (2026 - 1980) << 9 | 12 << 5 | 2
        try testing.expectEqual(@as(u16, 0x5d82), r.date);
        try testing.expectEqual(r.time, readLe(u16, zip, r.local_header_offset + 10));
        try testing.expectEqual(r.date, readLe(u16, zip, r.local_header_offset + 12));
    }
}

test "fromEpochSeconds gives the UTC calendar time" {
    // 2026-12-02 13:45:30 UTC
    const t: Timestamp = try .fromEpochSeconds(1796219130);
    try testing.expectEqual(Timestamp{ .year = 2026, .month = 12, .day = 2, .hour = 13, .minute = 45, .second = 30 }, t);
    try testing.expectEqual(Timestamp.dos_epoch, try Timestamp.fromEpochSeconds(315532800));
    // 2107-12-31 23:59:59 UTC, the last second zip can store.
    try testing.expectEqual(
        Timestamp{ .year = 2107, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 59 },
        try Timestamp.fromEpochSeconds(4354819199),
    );
    try testing.expectError(error.InvalidTimestamp, Timestamp.fromEpochSeconds(0));
    try testing.expectError(error.InvalidTimestamp, Timestamp.fromEpochSeconds(315532799));
    try testing.expectError(error.InvalidTimestamp, Timestamp.fromEpochSeconds(4354819200));
    try testing.expectError(error.InvalidTimestamp, Timestamp.fromEpochSeconds(std.math.maxInt(u64)));
}

test "rejects timestamps MS-DOS time cannot hold" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    const bad = [_]Timestamp{
        .{ .year = 1979, .month = 12, .day = 31 },
        .{ .year = 2108 },
        .{ .month = 0 },
        .{ .month = 13 },
        .{ .day = 0 },
        .{ .month = 2, .day = 30 },
        .{ .hour = 24 },
        .{ .minute = 60 },
        .{ .second = 60 },
    };
    for (bad) |t| {
        try testing.expectError(error.InvalidTimestamp, Writer.init(testing.allocator, &out.writer, .{ .timestamp = t }));
    }
    // The last day MS-DOS time can hold.
    var w: Writer = try .init(testing.allocator, &out.writer, .{ .timestamp = .{ .year = 2107, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 59 } });
    w.deinit();
}

test "rejects unsafe or malformed names and writes nothing for them" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: Writer = try .init(testing.allocator, &out.writer, .{});
    defer w.deinit();

    const bad = [_][]const u8{
        "",         "/etc/passwd", "..",    "../x",  "a/../b", "a/..",
        ".",        "./a",         "a/./b", "a//b",  "a\\b",   "a\x00b",
        "\xff\xfe", "a/",          "//",    "C:\\x",
    };
    for (bad) |name| {
        try testing.expectError(error.InvalidName, w.addFile(name, "x", .{}));
        try testing.expectError(error.InvalidName, w.addSymlink(name, "x", .{}));
    }
    for ([_][]const u8{ "", "/", "/abs", "../up", "a//", "a/b//" }) |name| {
        try testing.expectError(error.InvalidName, w.addDirectory(name, .{}));
    }
    const long: [std.math.maxInt(u16) + 1]u8 = @splat('x');
    try testing.expectError(error.NameTooLong, w.addFile(&long, "x", .{}));
    // A directory's slash counts towards the limit.
    try testing.expectError(error.NameTooLong, w.addDirectory(long[1..], .{}));

    try testing.expectEqual(@as(usize, 0), out.written().len);
    // Names that only look odd are fine.
    try w.addFile("..a/b..", "x", .{});
    try w.addFile(".hidden", "x", .{});
}

test "a failed output write leaves the writer safe to deinit" {
    var buf: [40]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var w: Writer = try .init(testing.allocator, &out, .{});
    defer w.deinit();
    try w.addFile("a", "fits", .{});
    try testing.expectError(error.WriteFailed, w.addFile("b", "does not fit", .{}));
}

test "rejects bad symlink targets" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    var w: Writer = try .init(testing.allocator, &out.writer, .{});
    defer w.deinit();
    try testing.expectError(error.InvalidSymlinkTarget, w.addSymlink("l", "", .{}));
    try testing.expectError(error.InvalidSymlinkTarget, w.addSymlink("l", "a\x00b", .{}));
}

test "rejects two entries with the same path" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    var w: Writer = try .init(testing.allocator, &out.writer, .{});
    defer w.deinit();
    try w.addDirectory("a", .{});
    try w.addFile("a/b", "x", .{});
    try testing.expectError(error.DuplicateName, w.addFile("a/b", "y", .{}));
    try testing.expectError(error.DuplicateName, w.addDirectory("a/", .{}));
    try testing.expectError(error.DuplicateName, w.addFile("a", "x", .{}));
    try testing.expectError(error.DuplicateName, w.addSymlink("a/b", "c", .{}));
    try w.finish();
}

test "rejects more entries than the end record can count" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    var w: Writer = try .init(testing.allocator, &out.writer, .{});
    defer w.deinit();
    var buf: [16]u8 = undefined;
    for (0..max_entries) |i| try w.addDirectory(try std.fmt.bufPrint(&buf, "{d}", .{i}), .{});
    try testing.expectError(error.TooManyEntries, w.addFile("one-more", "", .{}));
    try w.finish();
}

test "rejects an entry that would reach 4 GiB" {
    var out: std.Io.Writer.Discarding = .init(&.{});
    var w: Writer = try .init(testing.allocator, &out.writer, .{});
    defer w.deinit();

    // Pretend the archive is nearly 4 GiB long already. An entry must end
    // below 4 GiB, so the next offset still fits in 32 bits.
    w.offset = std.math.maxInt(u32) - 100;
    try w.addFile("fits", "x", .{}); // 30 + 4 + 1 bytes
    try testing.expectEqual(@as(u64, std.math.maxInt(u32) - 65), w.offset);
    try testing.expectError(error.TooLarge, w.addFile("too-far", repeat("x", 100), .{ .compression = .store }));
    // An entry that ends one byte short of the limit is fine.
    try w.addFile("last", repeat("x", 65 - 30 - 4 - 1), .{ .compression = .store });
    try testing.expectError(error.TooLarge, w.addDirectory("d", .{}));
    try testing.expectEqual(@as(u64, std.math.maxInt(u32) - 1), w.offset);
    // The central directory starts at 0xfffffffe, which still fits.
    try w.finish();
}

test "the same input gives the same bytes" {
    const build = struct {
        fn f(w: *Writer) !void {
            try w.addDirectory("App.app", .{});
            try w.addFile("App.app/bin", repeat("\x7fELF", 300), .{ .mode = 0o755 });
            try w.addSymlink("App.app/link", "bin", .{});
        }
    }.f;
    const a = try zipAlloc(.{}, build);
    defer testing.allocator.free(a);
    const b = try zipAlloc(.{}, build);
    defer testing.allocator.free(b);
    try testing.expectEqualSlices(u8, a, b);
}

/// Write `zip` to a file in `dir` and open a reader on it, as std.zip needs.
fn openZip(dir: std.Io.Dir, zip: []const u8, buf: []u8) !std.Io.File.Reader {
    const io = testing.io;
    try dir.writeFile(io, .{ .sub_path = "test.zip", .data = zip });
    const file = try dir.openFile(io, "test.zip", .{});
    return file.reader(io, buf);
}

test "std.zip extracts files, directories and deflated data" {
    const io = testing.io;
    const big = repeat("The quick brown fox jumps over the lazy dog.\n", 200);
    const zip = try zipAlloc(.{}, struct {
        fn f(w: *Writer) !void {
            try w.addDirectory("App.app", .{});
            try w.addDirectory("App.app/Contents", .{});
            try w.addFile("App.app/Contents/Info.plist", big, .{});
            try w.addFile("App.app/Contents/PkgInfo", "APPL????", .{ .compression = .store });
            try w.addFile("App.app/Contents/empty", "", .{});
        }
    }.f);
    defer testing.allocator.free(zip);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var read_buf: [512]u8 = undefined;
    var reader = try openZip(tmp.dir, zip, &read_buf);
    defer reader.file.close(io);

    try tmp.dir.createDir(io, "out", .default_dir);
    var dest = try tmp.dir.openDir(io, "out", .{});
    defer dest.close(io);
    try std.zip.extract(dest, &reader, .{});

    const plist = try dest.readFileAlloc(io, "App.app/Contents/Info.plist", testing.allocator, .unlimited);
    defer testing.allocator.free(plist);
    try testing.expectEqualStrings(big, plist);
    var small: [16]u8 = undefined;
    try testing.expectEqualStrings("APPL????", try dest.readFile(io, "App.app/Contents/PkgInfo", &small));
    try testing.expectEqualStrings("", try dest.readFile(io, "App.app/Contents/empty", &small));
}

test "std.zip reads a symlink entry's target as its data" {
    const io = testing.io;
    const zip = try zipAlloc(.{}, struct {
        fn f(w: *Writer) !void {
            try w.addSymlink("Current", "A", .{});
        }
    }.f);
    defer testing.allocator.free(zip);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var read_buf: [512]u8 = undefined;
    var reader = try openZip(tmp.dir, zip, &read_buf);
    defer reader.file.close(io);

    var it = try std.zip.Iterator.init(&reader);
    const entry = (try it.next()).?;
    var name_buf: [32]u8 = undefined;
    try testing.expectEqualStrings("Current", try entry.getFilename(&reader, &name_buf, .{}));
    var data_buf: [8]u8 = undefined;
    var data: std.Io.Writer = .fixed(&data_buf);
    try entry.extractTo(&reader, &data);
    try testing.expectEqualStrings("A", data.buffered());
    try testing.expectEqual(null, try it.next());
}

test "addTree adds a sorted tree, keeps symlinks and normalizes modes" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(io, "App.app/Contents/MacOS");
    try d.createDirPath(io, "App.app/Contents/Kit.framework/Versions/A");
    try d.writeFile(io, .{ .sub_path = "App.app/Contents/MacOS/app", .data = "bin", .flags = .{ .permissions = .fromMode(0o700) } });
    try d.writeFile(io, .{ .sub_path = "App.app/Contents/Info.plist", .data = "plist", .flags = .{ .permissions = .fromMode(0o600) } });
    try d.writeFile(io, .{ .sub_path = "App.app/Contents/Kit.framework/Versions/A/Kit", .data = "kit" });
    try d.symLink(io, "A", "App.app/Contents/Kit.framework/Versions/Current", .{ .is_directory = true });
    try d.symLink(io, "Versions/Current/Kit", "App.app/Contents/Kit.framework/Kit", .{});

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: Writer = try .init(testing.allocator, &out.writer, .{});
    defer w.deinit();
    try w.addTree(io, d, "App.app", "Bundle.app");
    try w.finish();

    var buf: [16]Record = undefined;
    const records = try readCentralDirectory(out.written(), &buf);
    const Expected = struct { []const u8, u32 };
    const expected = [_]Expected{
        .{ "Bundle.app/", 0o40755 },
        .{ "Bundle.app/Contents/", 0o40755 },
        .{ "Bundle.app/Contents/Info.plist", 0o100644 },
        .{ "Bundle.app/Contents/Kit.framework/", 0o40755 },
        .{ "Bundle.app/Contents/Kit.framework/Kit", 0o120755 },
        .{ "Bundle.app/Contents/Kit.framework/Versions/", 0o40755 },
        .{ "Bundle.app/Contents/Kit.framework/Versions/A/", 0o40755 },
        .{ "Bundle.app/Contents/Kit.framework/Versions/A/Kit", 0o100644 },
        .{ "Bundle.app/Contents/Kit.framework/Versions/Current", 0o120755 },
        .{ "Bundle.app/Contents/MacOS/", 0o40755 },
        .{ "Bundle.app/Contents/MacOS/app", 0o100755 },
    };
    try testing.expectEqual(expected.len, records.len);
    for (expected, records) |e, r| {
        try testing.expectEqualStrings(e[0], r.name);
        try testing.expectEqual(e[1], r.unixMode());
    }
    try testing.expectEqualStrings("A", records[8].storedData(out.written()));
    try testing.expectEqualStrings("Versions/Current/Kit", records[4].storedData(out.written()));
}

test "addTree with an empty prefix adds the contents at the top level" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/sub/f", .data = "f" });

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: Writer = try .init(testing.allocator, &out.writer, .{});
    defer w.deinit();
    try w.addTree(io, tmp.dir, "root", "");
    try w.finish();

    var buf: [4]Record = undefined;
    const records = try readCentralDirectory(out.written(), &buf);
    try testing.expectEqual(@as(usize, 2), records.len);
    try testing.expectEqualStrings("sub/", records[0].name);
    try testing.expectEqualStrings("sub/f", records[1].name);
}

test "addTree gives the same bytes for the same tree" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Created out of order, so directory order differs from sorted order.
    for ([_][]const u8{ "t/zeta", "t/alpha", "t/mid/b", "t/mid/a", "t/Beta" }) |p| {
        if (std.fs.path.dirname(p)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = p });
    }
    var zips: [2][]u8 = undefined;
    for (&zips) |*z| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        var w: Writer = try .init(testing.allocator, &out.writer, .{});
        defer w.deinit();
        try w.addTree(io, tmp.dir, "t", "t");
        try w.finish();
        z.* = try out.toOwnedSlice();
    }
    defer for (zips) |z| testing.allocator.free(z);
    try testing.expectEqualSlices(u8, zips[0], zips[1]);

    var buf: [8]Record = undefined;
    const records = try readCentralDirectory(zips[0], &buf);
    const names = [_][]const u8{ "t/", "t/Beta", "t/alpha", "t/mid/", "t/mid/a", "t/mid/b", "t/zeta" };
    try testing.expectEqual(names.len, records.len);
    for (names, records) |n, r| try testing.expectEqualStrings(n, r.name);
}
