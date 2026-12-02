// SPDX-License-Identifier: Apache-2.0

//! Drag-to-install disk images: put a built `.app` on an HFS+ volume next
//! to a link to /Applications, and write the volume as a UDZO `.dmg`.
//!
//! ```zig
//! var app = try std.Io.Dir.cwd().openDir(io, "zig-out/UTCBar.app", .{ .iterate = true });
//! defer app.close(io);
//! try macpack.dmg.create(gpa, io, writer, app, .{
//!     .volume_name = "UTCBar",
//!     .app_name = "UTCBar.app",
//! });
//! ```
//!
//! `create` is `Image.init`, which loads the app and plans the volume, then
//! `Image.write`. Call them apart to find every problem with the app
//! before creating any output.
//!
//! The volume holds exactly two entries at its root:
//!
//! - the app, loaded with `hfsplus.Tree.addFromDir`: folders, files and
//!   symbolic links, with their modes, and every owner set to user 99
//! - `Applications`, a symbolic link to `/Applications`, unless
//!   `Options.applications_link` is false
//!
//! This module only composes `hfsplus` and `udif`. The same app always
//! gives the same bytes. There is no background image and no `.DS_Store`
//! window layout, so the Finder shows the volume with its default view.

const std = @import("std");
const hfsplus = @import("hfsplus.zig");
const udif = @import("udif.zig");
const Tree = hfsplus.Tree;

pub const Options = struct {
    /// The name the volume mounts under, such as "UTCBar".
    volume_name: []const u8,
    /// The app's name on the volume, such as "UTCBar.app". It is not taken
    /// from the directory, whose own name may be a build cache hash.
    app_name: []const u8,
    /// Add `Applications`, a symbolic link to `/Applications`, so that the
    /// app can be dragged onto it.
    applications_link: bool = true,
    /// The date of the volume and of everything on it, in seconds since
    /// the Unix epoch. The default is fixed, so the output is reproducible.
    timestamp: i64 = hfsplus.default_timestamp,
    /// Free space to leave on the volume, in bytes. The volume is mounted
    /// read-only, so none is needed.
    slack: u64 = 0,
    /// zlib effort for the image's chunks.
    compression: std.compress.flate.Compress.Options = .best,
    /// Filled in when the volume cannot hold one entry.
    diagnostic: ?*Diagnostic = null,
};

/// Says which entry an error is about.
pub const Diagnostic = struct {
    buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: ?usize = null,

    /// The entry's path on the volume, such as
    /// "UTCBar.app/Contents/Resources/a.txt", or null if no one entry was
    /// to blame. A path longer than the buffer is cut short.
    pub fn path(d: *const Diagnostic) ?[]const u8 {
        return d.buf[0 .. d.len orelse return null];
    }

    fn set(d: *Diagnostic, gpa: std.mem.Allocator, tree: *const Tree, node: Tree.Id) void {
        const full = tree.pathAlloc(gpa, node) catch return;
        defer gpa.free(full);
        const len = @min(full.len, d.buf.len);
        @memcpy(d.buf[0..len], full[0..len]);
        d.len = len;
    }
};

pub const InitError = Tree.LoadError || hfsplus.InitError;
pub const WriteError = hfsplus.WriteError || udif.Error || std.mem.Allocator.Error;
pub const Error = InitError || WriteError;

/// The tree of the volume: the contents of `app` in a folder named
/// `options.app_name`, then the link to /Applications. `app` must be open
/// for iteration, and must stay open until the tree is written, because
/// its files are read then. The caller owns the tree.
pub fn volumeTree(
    gpa: std.mem.Allocator,
    io: std.Io,
    app: std.Io.Dir,
    options: Options,
) Tree.LoadError!Tree {
    var tree: Tree = try .init(gpa);
    errdefer tree.deinit();
    _ = try tree.addFromDir(io, .root, options.app_name, app, .{});
    if (options.applications_link) {
        _ = try tree.addSymlink(.root, "Applications", "/Applications", .symlink);
    }
    return tree;
}

/// A planned disk image: the app is loaded and the volume laid out, so
/// every problem with the app has shown up, but nothing is written yet.
pub const Image = struct {
    gpa: std.mem.Allocator,
    /// On the heap, because `volume` points at it.
    tree: *Tree,
    volume: hfsplus.Volume,
    compression: std.compress.flate.Compress.Options,

    /// Load `app`, which must be open for iteration, and plan its volume.
    /// `app` must stay open until the image is written, because its files
    /// are read then.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, app: std.Io.Dir, options: Options) InitError!Image {
        const tree = try gpa.create(Tree);
        errdefer gpa.destroy(tree);
        tree.* = try volumeTree(gpa, io, app, options);
        errdefer tree.deinit();

        var blame: hfsplus.Diagnostic = .{};
        var volume = hfsplus.Volume.init(gpa, io, tree, .{
            .volume_name = options.volume_name,
            .timestamp = options.timestamp,
            .slack = options.slack,
            .diagnostic = &blame,
        }) catch |err| {
            if (options.diagnostic) |d| if (blame.node) |node| d.set(gpa, tree, node);
            return err;
        };
        errdefer volume.deinit();
        // `write` holds the whole volume in memory at once.
        if (std.math.cast(usize, volume.size()) == null) return error.VolumeTooLarge;

        return .{ .gpa = gpa, .tree = tree, .volume = volume, .compression = options.compression };
    }

    pub fn deinit(image: *Image) void {
        image.volume.deinit();
        image.tree.deinit();
        image.gpa.destroy(image.tree);
        image.* = undefined;
    }

    /// Write the UDZO image. The volume is built in memory before it is
    /// compressed, so this needs about as much memory as the app's size.
    pub fn write(image: *const Image, io: std.Io, w: *std.Io.Writer) WriteError!void {
        const raw = try image.gpa.alloc(u8, @intCast(image.volume.size()));
        defer image.gpa.free(raw);
        var raw_writer: std.Io.Writer = .fixed(raw);
        try image.volume.write(io, &raw_writer);
        std.debug.assert(raw_writer.end == raw.len);

        try udif.write(image.gpa, w, raw, .{ .compression = image.compression });
    }
};

/// Write a UDZO disk image holding the app in `app`, which must be open
/// for iteration: `Image.init`, then `Image.write`.
pub fn create(
    gpa: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
    app: std.Io.Dir,
    options: Options,
) Error!void {
    var image: Image = try .init(gpa, io, app, options);
    defer image.deinit();
    try image.write(io, w);
}

const testing = std.testing;
const gpa_for_tests = testing.allocator;

/// Bytes that are not all the same, a little under two blocks long.
const exe_bytes: [7000]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var bytes: [7000]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 8));
    break :blk bytes;
};

/// Make a small app bundle in `dir`: an executable, an Info.plist, nested
/// folders, a framework with its version symlinks, and a signature folder.
/// Every mode is set outright, since creation modes pass through the umask.
fn makeApp(dir: std.Io.Dir) !void {
    const io = testing.io;
    try dir.createDirPath(io, "Contents/MacOS");
    try dir.createDirPath(io, "Contents/Resources/en.lproj");
    try dir.createDirPath(io, "Contents/Frameworks/Kit.framework/Versions/A/Resources");
    try dir.createDirPath(io, "Contents/_CodeSignature");
    try dir.writeFile(io, .{ .sub_path = "Contents/Info.plist", .data = "<plist version=\"1.0\"><dict/></plist>\n" });
    try dir.writeFile(io, .{ .sub_path = "Contents/PkgInfo", .data = "APPL????" });
    try dir.writeFile(io, .{ .sub_path = "Contents/MacOS/Demo", .data = &exe_bytes });
    try dir.writeFile(io, .{ .sub_path = "Contents/Resources/greeting.txt", .data = "hello\n" });
    try dir.writeFile(io, .{ .sub_path = "Contents/Resources/en.lproj/InfoPlist.strings", .data = "\"a\" = \"b\";\n" });
    try dir.writeFile(io, .{ .sub_path = "Contents/Frameworks/Kit.framework/Versions/A/Kit", .data = exe_bytes[0..100] });
    try dir.writeFile(io, .{ .sub_path = "Contents/Frameworks/Kit.framework/Versions/A/Resources/Info.plist", .data = "<plist/>\n" });
    try dir.writeFile(io, .{ .sub_path = "Contents/_CodeSignature/CodeResources", .data = "<plist/>\n" });
    try dir.symLink(io, "A", "Contents/Frameworks/Kit.framework/Versions/Current", .{ .is_directory = true });
    try dir.symLink(io, "Versions/Current/Kit", "Contents/Frameworks/Kit.framework/Kit", .{});
    try dir.symLink(io, "Versions/Current/Resources", "Contents/Frameworks/Kit.framework/Resources", .{ .is_directory = true });

    try dir.setPermissions(io, .fromMode(0o755));
    const modes = [_]struct { []const u8, u16 }{
        .{ "Contents", 0o755 },
        .{ "Contents/MacOS", 0o755 },
        .{ "Contents/MacOS/Demo", 0o755 },
        .{ "Contents/Info.plist", 0o644 },
        .{ "Contents/PkgInfo", 0o644 },
        .{ "Contents/Resources", 0o755 },
        .{ "Contents/Resources/greeting.txt", 0o644 },
        .{ "Contents/Resources/en.lproj", 0o755 },
        .{ "Contents/Resources/en.lproj/InfoPlist.strings", 0o644 },
        .{ "Contents/Frameworks", 0o755 },
        .{ "Contents/Frameworks/Kit.framework", 0o755 },
        .{ "Contents/Frameworks/Kit.framework/Versions", 0o755 },
        .{ "Contents/Frameworks/Kit.framework/Versions/A", 0o755 },
        .{ "Contents/Frameworks/Kit.framework/Versions/A/Kit", 0o755 },
        .{ "Contents/Frameworks/Kit.framework/Versions/A/Resources", 0o755 },
        .{ "Contents/Frameworks/Kit.framework/Versions/A/Resources/Info.plist", 0o644 },
        .{ "Contents/_CodeSignature", 0o755 },
        .{ "Contents/_CodeSignature/CodeResources", 0o644 },
    };
    for (modes) |entry| try dir.setFilePermissions(io, entry[0], .fromMode(entry[1]), .{});
}

const Want = struct {
    path: []const u8,
    kind: std.meta.Tag(Tree.Node.Kind),
    mode: u12,
    /// A link's target, or a file's path inside the app.
    detail: []const u8 = "",
};

/// The volume tree of `makeApp`, in tree order.
const want_tree = [_]Want{
    .{ .path = "Demo.app", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/Frameworks", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/Frameworks/Kit.framework", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/Frameworks/Kit.framework/Kit", .kind = .symlink, .mode = 0o755, .detail = "Versions/Current/Kit" },
    .{ .path = "Demo.app/Contents/Frameworks/Kit.framework/Resources", .kind = .symlink, .mode = 0o755, .detail = "Versions/Current/Resources" },
    .{ .path = "Demo.app/Contents/Frameworks/Kit.framework/Versions", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/Frameworks/Kit.framework/Versions/A", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/Frameworks/Kit.framework/Versions/A/Kit", .kind = .file, .mode = 0o755, .detail = "Contents/Frameworks/Kit.framework/Versions/A/Kit" },
    .{ .path = "Demo.app/Contents/Frameworks/Kit.framework/Versions/A/Resources", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/Frameworks/Kit.framework/Versions/A/Resources/Info.plist", .kind = .file, .mode = 0o644, .detail = "Contents/Frameworks/Kit.framework/Versions/A/Resources/Info.plist" },
    .{ .path = "Demo.app/Contents/Frameworks/Kit.framework/Versions/Current", .kind = .symlink, .mode = 0o755, .detail = "A" },
    .{ .path = "Demo.app/Contents/Info.plist", .kind = .file, .mode = 0o644, .detail = "Contents/Info.plist" },
    .{ .path = "Demo.app/Contents/MacOS", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/MacOS/Demo", .kind = .file, .mode = 0o755, .detail = "Contents/MacOS/Demo" },
    .{ .path = "Demo.app/Contents/PkgInfo", .kind = .file, .mode = 0o644, .detail = "Contents/PkgInfo" },
    .{ .path = "Demo.app/Contents/Resources", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/Resources/en.lproj", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/Resources/en.lproj/InfoPlist.strings", .kind = .file, .mode = 0o644, .detail = "Contents/Resources/en.lproj/InfoPlist.strings" },
    .{ .path = "Demo.app/Contents/Resources/greeting.txt", .kind = .file, .mode = 0o644, .detail = "Contents/Resources/greeting.txt" },
    .{ .path = "Demo.app/Contents/_CodeSignature", .kind = .dir, .mode = 0o755 },
    .{ .path = "Demo.app/Contents/_CodeSignature/CodeResources", .kind = .file, .mode = 0o644, .detail = "Contents/_CodeSignature/CodeResources" },
    .{ .path = "Applications", .kind = .symlink, .mode = 0o755, .detail = "/Applications" },
};

fn expectTree(tree: *const Tree, want: []const Want) !void {
    try testing.expectEqual(want.len + 1, tree.nodes.items.len);
    for (want, 1..) |w, i| {
        const node = tree.nodes.items[i];
        const path = try tree.pathAlloc(gpa_for_tests, @fromBackingInt(@intCast(i)));
        defer gpa_for_tests.free(path);
        errdefer std.debug.print("at {s}\n", .{path});
        try testing.expectEqualStrings(w.path, path);
        try testing.expectEqual(w.kind, std.meta.activeTag(node.kind));
        try testing.expectEqual(w.mode, node.attrs.mode);
        try testing.expectEqual(@as(u32, Tree.unknown_id), node.attrs.uid);
        try testing.expectEqual(@as(u32, Tree.unknown_id), node.attrs.gid);
        switch (node.kind) {
            .dir => {},
            .symlink => |target| try testing.expectEqualStrings(w.detail, target),
            .file => |source| try testing.expectEqualStrings(w.detail, source.path.sub_path),
        }
    }
}

const demo_options: Options = .{ .volume_name = "Demo", .app_name = "Demo.app" };

fn createAlloc(app: std.Io.Dir, options: Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa_for_tests);
    errdefer out.deinit();
    try create(gpa_for_tests, testing.io, &out.writer, app, options);
    return out.toOwnedSlice();
}

/// The raw volume inside a UDZO image.
fn extractVolume(image: []const u8) ![]u8 {
    return udif.internal.extract(gpa_for_tests, image);
}

test "the volume holds the app and a link to /Applications" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeApp(tmp.dir);

    var tree = try volumeTree(gpa_for_tests, testing.io, tmp.dir, demo_options);
    defer tree.deinit();
    try expectTree(&tree, &want_tree);
    // Every file is read from the app directory itself.
    for (tree.nodes.items) |node| switch (node.kind) {
        .file => |source| try testing.expectEqual(tmp.dir.handle, source.path.dir.handle),
        else => {},
    };
}

test "the link to /Applications can be left out" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeApp(tmp.dir);

    var options = demo_options;
    options.applications_link = false;
    var tree = try volumeTree(gpa_for_tests, testing.io, tmp.dir, options);
    defer tree.deinit();
    try expectTree(&tree, want_tree[0 .. want_tree.len - 1]);
}

test "the image is the HFS+ volume of the tree, wrapped as UDZO" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeApp(tmp.dir);

    const options: Options = .{
        .volume_name = "Demo \u{e9}t\u{e9}",
        .app_name = "Demo.app",
        .timestamp = 1_796_169_600,
        .slack = 1 << 20,
    };
    const image = try createAlloc(tmp.dir, options);
    defer gpa_for_tests.free(image);
    const volume = try extractVolume(image);
    defer gpa_for_tests.free(volume);

    var tree = try volumeTree(gpa_for_tests, testing.io, tmp.dir, options);
    defer tree.deinit();
    var want: std.Io.Writer.Allocating = .init(gpa_for_tests);
    defer want.deinit();
    try hfsplus.write(gpa_for_tests, testing.io, &want.writer, &tree, .{
        .volume_name = options.volume_name,
        .timestamp = options.timestamp,
        .slack = options.slack,
    });
    try testing.expectEqualSlices(u8, want.written(), volume);

    // The volume header: 'H+', and the modify date from the timestamp.
    try testing.expectEqualSlices(u8, "H+", volume[1024..][0..2]);
    const hfs_epoch_offset = 2_082_844_800;
    try testing.expectEqual(@as(u32, 1_796_169_600 + hfs_epoch_offset), std.mem.readInt(u32, volume[1024 + 20 ..][0..4], .big));
    // The slack shows as free blocks.
    try testing.expectEqual(@as(u32, (1 << 20) / 4096), std.mem.readInt(u32, volume[1024 + 48 ..][0..4], .big));
}

test "an image planned first, then written, is what create writes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeApp(tmp.dir);
    const want = try createAlloc(tmp.dir, demo_options);
    defer gpa_for_tests.free(want);

    var image: Image = try .init(gpa_for_tests, testing.io, tmp.dir, demo_options);
    defer image.deinit();
    // Planning loads every entry and sizes the volume before anything is
    // written.
    try testing.expectEqual(want_tree.len + 1, image.tree.nodes.items.len);
    try testing.expect(image.volume.size() > exe_bytes.len);
    var got: std.Io.Writer.Allocating = .init(gpa_for_tests);
    defer got.deinit();
    try image.write(testing.io, &got.writer);
    try testing.expectEqualSlices(u8, want, got.written());
}

test "the same app gives the same bytes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeApp(tmp.dir);
    const first = try createAlloc(tmp.dir, demo_options);
    defer gpa_for_tests.free(first);
    const second = try createAlloc(tmp.dir, demo_options);
    defer gpa_for_tests.free(second);
    try testing.expectEqualSlices(u8, first, second);
}

test "names that clash on HFS+ are reported with their path" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeApp(tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "Contents/Resources/a.txt", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Contents/Resources/A.txt", .data = "2" });
    // A case-insensitive host holds one file, and there is nothing to clash.
    const lower = try tmp.dir.readFileAlloc(io, "Contents/Resources/a.txt", gpa_for_tests, .limited(8));
    defer gpa_for_tests.free(lower);
    if (std.mem.eql(u8, lower, "2")) return error.SkipZigTest;

    var diagnostic: Diagnostic = .{};
    var options = demo_options;
    options.diagnostic = &diagnostic;
    try testing.expectError(error.DuplicateName, createAlloc(tmp.dir, options));
    // Byte order loads "A.txt" first, so "a.txt" is the one that clashes.
    try testing.expectEqualStrings("Demo.app/Contents/Resources/a.txt", diagnostic.path().?);
}

test "an app named like the link clashes with it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var diagnostic: Diagnostic = .{};
    try testing.expectError(error.DuplicateName, createAlloc(tmp.dir, .{
        .volume_name = "Demo",
        .app_name = "applications",
        .diagnostic = &diagnostic,
    }));
    try testing.expectEqualStrings("Applications", diagnostic.path().?);
}

test "rejects an app name that is not one path component" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var diagnostic: Diagnostic = .{};
    try testing.expectError(error.InvalidName, createAlloc(tmp.dir, .{
        .volume_name = "Demo",
        .app_name = "a/Demo.app",
        .diagnostic = &diagnostic,
    }));
    try testing.expectEqual(@as(?[]const u8, null), diagnostic.path());
    try testing.expectError(error.InvalidVolumeName, createAlloc(tmp.dir, .{ .volume_name = "", .app_name = "Demo.app" }));
}

test "frees everything when allocation fails" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeApp(tmp.dir);
    try testing.checkAllAllocationFailures(gpa_for_tests, createOnce, .{tmp.dir});
}

fn createOnce(allocator: std.mem.Allocator, app: std.Io.Dir) !void {
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try create(allocator, testing.io, &discard.writer, app, demo_options);
}
