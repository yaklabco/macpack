// SPDX-License-Identifier: Apache-2.0

//! `zig build check-udif`: wrap volumes with `udif.write` and check the
//! images with independent tools.
//!
//! On Linux, 7-Zip tests and extracts an image of arbitrary bytes, and the
//! extracted bytes must match the input.
//!
//! On macOS, hdiutil makes a raw HFS+ volume holding one file. macpack wraps
//! it, then hdiutil verifies, describes and mounts the image, and the file
//! must read back intact. The check also prints how hdiutil lays out its own
//! UDZO images, as evidence for the layout macpack writes.
//!
//! Usage: check-udif <work-dir>

const std = @import("std");
const builtin = @import("builtin");
const macpack = @import("macpack");
const udif = macpack.udif;

const Io = std.Io;
const Allocator = std.mem.Allocator;

const sample_text = "hello from macpack\n";
const max_image_size = 64 << 20;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: check-udif <work-dir>\n", .{});
        return 2;
    }
    var ctx: Context = .{ .io = init.io, .gpa = init.gpa, .arena = arena, .work = args[1] };
    try Io.Dir.cwd().createDirPath(ctx.io, ctx.work);

    const result = if (builtin.os.tag == .macos) checkWithHdiutil(&ctx) else checkWith7z(&ctx);
    result catch |err| {
        std.debug.print("check-udif: FAILED: {t}\n", .{err});
        return 1;
    };
    std.debug.print("check-udif: OK\n", .{});
    return 0;
}

const Context = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    /// Absolute path of a directory this check owns.
    work: []const u8,

    fn path(ctx: *Context, name: []const u8) ![]u8 {
        return std.fs.path.join(ctx.arena, &.{ ctx.work, name });
    }

    /// Run a command in the work directory and return its stdout. Fails
    /// with a clear message when the tool is missing or exits non-zero.
    fn run(ctx: *Context, argv: []const []const u8) ![]u8 {
        std.debug.print("$", .{});
        for (argv) |a| std.debug.print(" {s}", .{a});
        std.debug.print("\n", .{});
        const r = std.process.run(ctx.arena, ctx.io, .{
            .argv = argv,
            .cwd = .{ .path = ctx.work },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
        }) catch |err| switch (err) {
            error.FileNotFound => {
                std.debug.print("check-udif: {s} is not installed. {s}\n", .{ argv[0], installHint(argv[0]) });
                return error.ToolMissing;
            },
            else => return err,
        };
        std.debug.print("{s}", .{r.stdout});
        if (r.term != .exited or r.term.exited != 0) {
            std.debug.print("{s}check-udif: {s} failed: {f}\n", .{ r.stderr, argv[0], r.term });
            return error.CommandFailed;
        }
        return r.stdout;
    }

    fn writeFile(ctx: *Context, name: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try ctx.path(name), .data = data });
    }

    fn readFile(ctx: *Context, name: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(ctx.io, try ctx.path(name), ctx.arena, .limited(max_image_size));
    }

    /// Remove `name` if it exists, so a rerun starts clean.
    fn remove(ctx: *Context, name: []const u8) !void {
        try Io.Dir.cwd().deleteTree(ctx.io, try ctx.path(name));
    }

    fn wrap(ctx: *Context, volume: []const u8, name: []const u8) ![]u8 {
        var out: Io.Writer.Allocating = .init(ctx.arena);
        try udif.write(ctx.gpa, &out.writer, volume, .{});
        try ctx.writeFile(name, out.written());
        std.debug.print("wrote {s}: {d} bytes for a {d}-byte volume\n", .{ name, out.written().len, volume.len });
        return out.written();
    }
};

fn installHint(tool: []const u8) []const u8 {
    if (std.mem.eql(u8, tool, "7z"))
        return "Install p7zip (apt-get install p7zip-full, or nix shell nixpkgs#p7zip).";
    return "It ships with macOS.";
}

/// A volume of arbitrary bytes: text, zero runs and a zero tail, 3 MiB and
/// 5 sectors long, so the last chunk is short.
fn sampleVolume(gpa: Allocator) ![]u8 {
    const volume = try gpa.alloc(u8, 3 * 1024 * 1024 + 5 * 512);
    var prng: std.Random.DefaultPrng = .init(0x6d6163706163);
    for (volume) |*b| b.* = prng.random().intRangeAtMost(u8, 'a', 'z');
    @memset(volume[1024 * 1024 .. 2 * 1024 * 1024], 0);
    @memset(volume[volume.len - 3 * 512 ..], 0);
    return volume;
}

fn checkWith7z(ctx: *Context) !void {
    const volume = try sampleVolume(ctx.arena);
    _ = try ctx.wrap(volume, "sample.dmg");

    const listing = try ctx.run(&.{ "7z", "l", "-slt", "-tdmg", "sample.dmg" });
    if (std.mem.indexOf(u8, listing, "Type = Dmg") == null) return error.NotReadAsDmg;

    const tested = try ctx.run(&.{ "7z", "t", "-tdmg", "sample.dmg" });
    if (std.mem.indexOf(u8, tested, "Everything is Ok") == null) return error.TestFailed;

    try ctx.remove("extracted");
    _ = try ctx.run(&.{ "7z", "x", "-y", "-tdmg", "-oextracted", "sample.dmg" });

    // -tdmg stops 7-Zip from opening the volume inside as an archive. The
    // image holds one partition, which 7-Zip extracts as one file.
    var dir = try Io.Dir.cwd().openDir(ctx.io, try ctx.path("extracted"), .{ .iterate = true });
    defer dir.close(ctx.io);
    var it = dir.iterate();
    var found: ?[]const u8 = null;
    while (try it.next(ctx.io)) |entry| {
        std.debug.print("extracted: {s}\n", .{entry.name});
        if (found != null) return error.MoreThanOnePartition;
        found = try ctx.arena.dupe(u8, entry.name);
    }
    const name = found orelse return error.NothingExtracted;
    const back = try dir.readFileAlloc(ctx.io, name, ctx.arena, .limited(max_image_size));
    if (!std.mem.eql(u8, back, volume)) return error.ExtractedBytesDiffer;
    std.debug.print("7z extracted the {d}-byte volume intact\n", .{back.len});
}

fn checkWithHdiutil(ctx: *Context) !void {
    try ctx.remove("src");
    try Io.Dir.cwd().createDirPath(ctx.io, try ctx.path("src"));
    try ctx.writeFile("src/hello.txt", sample_text);

    // Carry on after a reference failure so one run gathers all the
    // evidence, then fail at the end.
    const reference = describeReference(ctx);
    defer reference catch |err| std.debug.print("check-udif: reading hdiutil's own images failed: {t}\n", .{err});
    try checkMacpackImage(ctx);
    try reference;
}

fn checkMacpackImage(ctx: *Context) !void {
    // A raw HFS+ volume with no partition map. UDTO output is raw sectors.
    try ctx.remove("volume.cdr");
    _ = try ctx.run(&.{
        "hdiutil", "create", "-quiet",  "-srcfolder", "src",      "-fs",     "HFS+",
        "-layout", "NONE",   "-format", "UDTO",       "-volname", "Macpack", "volume",
    });
    const volume = try ctx.readFile("volume.cdr");
    const image = try ctx.wrap(volume, "macpack.dmg");
    try describe(ctx, "macpack.dmg", image);

    _ = try ctx.run(&.{ "hdiutil", "verify", "macpack.dmg" });

    try ctx.remove("mnt");
    _ = try ctx.run(&.{ "hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", "mnt", "macpack.dmg" });
    defer _ = ctx.run(&.{ "hdiutil", "detach", "mnt" }) catch {};
    const text = try ctx.readFile("mnt/hello.txt");
    if (!std.mem.eql(u8, text, sample_text)) return error.MountedFileDiffers;
    std.debug.print("mounted image holds hello.txt intact\n", .{});
}

/// Print how hdiutil lays out a UDZO image made from a folder, with its
/// default layout and with no partition map. The images must also pass
/// macpack's reader, which checks the checksum rules macpack writes by.
fn describeReference(ctx: *Context) !void {
    const variants = [_]struct { name: []const u8, layout: ?[]const u8 }{
        .{ .name = "hdiutil-default", .layout = null },
        .{ .name = "hdiutil-none", .layout = "NONE" },
    };
    var result: anyerror!void = {};
    for (variants) |v| {
        const file = try std.fmt.allocPrint(ctx.arena, "{s}.dmg", .{v.name});
        try ctx.remove(file);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(ctx.arena, &.{ "hdiutil", "create", "-quiet", "-srcfolder", "src", "-fs", "HFS+", "-format", "UDZO", "-volname", "Reference" });
        if (v.layout) |l| try argv.appendSlice(ctx.arena, &.{ "-layout", l });
        try argv.append(ctx.arena, v.name);
        _ = try ctx.run(argv.items);
        describe(ctx, file, try ctx.readFile(file)) catch |err| {
            std.debug.print("check-udif: {s}: {t}\n", .{ file, err });
            result = err;
        };
    }
    return result;
}

/// Print an image's trailer and block tables, then hdiutil's view of it.
fn describe(ctx: *Context, file: []const u8, image: []const u8) !void {
    const r = udif.internal;
    const t = try r.parseTrailer(image);
    std.debug.print(
        \\== {s}: {d} bytes
        \\koly: version {d}, flags 0x{x}, variant {d}, sectors {d}
        \\  data fork {d}+{d}, rsrc fork {d}+{d}, xml {d}+{d}
        \\  segment {d}/{d}, id {x}
        \\  data checksum type {d} 0x{x:0>8}, master checksum type {d} 0x{x:0>8}
        \\
    , .{
        file,               image.len,
        t.version,          t.flags,
        t.image_variant,    t.sector_count,
        t.data_fork_offset, t.data_fork_length,
        t.rsrc_fork_offset, t.rsrc_fork_length,
        t.xml_offset,       t.xml_length,
        t.segment_number,   t.segment_count,
        &t.segment_id,      t.data_checksum_type,
        t.data_checksum,    t.master_checksum_type,
        t.master_checksum,
    });
    const xml = image[t.xml_offset..][0..t.xml_length];
    std.debug.print("resource-fork entries:", .{});
    for ([_][]const u8{ "blkx", "plst", "cSum", "nsiz", "size" }) |kind| {
        const entries = try r.parseEntries(ctx.gpa, xml, kind);
        defer r.freeEntries(ctx.gpa, entries);
        if (entries.len > 0) std.debug.print(" {s}({d})", .{ kind, entries.len });
    }
    std.debug.print("\n", .{});

    const blkx = try r.parseEntries(ctx.gpa, xml, "blkx");
    defer r.freeEntries(ctx.gpa, blkx);
    for (blkx) |e| {
        const table = try r.parseBlockTable(ctx.gpa, e.data);
        defer ctx.gpa.free(table.chunks);
        std.debug.print(
            "blkx ID {s} Attributes {s} Name \"{s}\" CFName \"{s}\": sectors {d}+{d}, buffers {d}, descriptors 0x{x}, checksum type {d} 0x{x:0>8}, {d} chunks:",
            .{ e.id, e.attributes, e.name, e.cf_name, table.sector, table.sector_count, table.buffers_needed, table.block_descriptors, table.checksum_type, table.checksum, table.chunks.len },
        );
        for (table.chunks) |c| std.debug.print(" {x}:{d}", .{ @backingInt(c.type), c.sector_count });
        std.debug.print("\n", .{});
    }
    const plst = try r.parseEntries(ctx.gpa, xml, "plst");
    defer r.freeEntries(ctx.gpa, plst);
    for (plst) |e| {
        std.debug.print("plst ID {s} Attributes {s} Name \"{s}\": {d} bytes\n", .{ e.id, e.attributes, e.name, e.data.len });
        // Print each 16-byte row that is not all zero.
        var off: usize = 0;
        while (off < e.data.len) : (off += 16) {
            const row = e.data[off..@min(off + 16, e.data.len)];
            if (std.mem.allEqual(u8, row, 0)) continue;
            std.debug.print("  {x:0>4}: {x}\n", .{ off, row });
        }
    }
    // Small property lists are printed whole.
    if (xml.len <= 4096) std.debug.print("{s}\n", .{xml});

    _ = try ctx.run(&.{ "hdiutil", "imageinfo", file });
    // Evidence only: older and newer hdiutil differ in whether pmap exists.
    _ = ctx.run(&.{ "hdiutil", "pmap", file }) catch {};

    const raw = try r.extract(ctx.gpa, image);
    defer ctx.gpa.free(raw);
    std.debug.print("macpack's reader expanded {d} bytes and every checksum matched\n", .{raw.len});
}
