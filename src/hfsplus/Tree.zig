// SPDX-License-Identifier: Apache-2.0

//! The directory tree to put on a volume: folders, regular files and
//! symbolic links, each with a POSIX mode, owner and group.
//!
//! Build one by hand with `addDir`, `addFile` and `addSymlink`, or load a
//! directory from disk with `fromDir`. Entries keep the order they were
//! added in. Catalog node IDs and file data follow that order, so the same
//! calls always give the same volume.

const std = @import("std");
const Tree = @This();

/// Owns names, symlink targets and paths.
arena: std.heap.ArenaAllocator,
nodes: std.ArrayList(Node),

/// The user and group ID that macOS treats as "unknown". A file owned by
/// user 99 appears to belong to whoever looks at it (TN1150, HFS Plus
/// Permissions).
pub const unknown_id = 99;

/// Names one entry of a tree.
pub const Id = enum(u32) {
    root = 0,
    _,
};

pub const Attrs = struct {
    /// Permission bits, with setuid, setgid and sticky.
    mode: u12,
    uid: u32 = unknown_id,
    gid: u32 = unknown_id,

    pub const dir: Attrs = .{ .mode = 0o755 };
    pub const file: Attrs = .{ .mode = 0o644 };
    pub const executable: Attrs = .{ .mode = 0o755 };
    pub const symlink: Attrs = .{ .mode = 0o755 };
};

/// Where a regular file's bytes come from.
pub const Source = union(enum) {
    /// Borrowed. The caller keeps them alive until the volume is written.
    bytes: []const u8,
    /// A file to read when the volume is written. `dir` must stay open
    /// until then. Its size is taken when the volume is planned, and
    /// writing fails if it has changed.
    path: Path,

    pub const Path = struct {
        dir: std.Io.Dir,
        sub_path: []const u8,
    };
};

pub const Node = struct {
    parent: Id,
    /// UTF-8. Empty for the root, which takes the volume name.
    name: []const u8,
    attrs: Attrs,
    kind: Kind,

    pub const Kind = union(enum) {
        dir,
        file: Source,
        /// The link's target path.
        symlink: []const u8,
    };
};

pub const AddError = error{
    /// The name is empty, is "." or "..", or holds a '/' or a NUL.
    InvalidName,
    /// The target is empty or holds a NUL.
    InvalidSymlinkTarget,
    /// The parent is a file or a symbolic link.
    NotADirectory,
    OutOfMemory,
};

/// An empty tree: a root folder with mode 0755.
pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Tree {
    var tree: Tree = .{ .arena = .init(gpa), .nodes = .empty };
    errdefer tree.deinit();
    try tree.nodes.append(gpa, .{ .parent = .root, .name = "", .attrs = .dir, .kind = .dir });
    return tree;
}

pub fn deinit(tree: *Tree) void {
    tree.nodes.deinit(tree.arena.child_allocator);
    tree.arena.deinit();
    tree.* = undefined;
}

pub fn node(tree: *const Tree, id: Id) *const Node {
    return &tree.nodes.items[@backingInt(id)];
}

/// Set the mode, owner and group of the root folder.
pub fn setRootAttrs(tree: *Tree, attrs: Attrs) void {
    tree.nodes.items[0].attrs = attrs;
}

pub fn addDir(tree: *Tree, parent: Id, name: []const u8, attrs: Attrs) AddError!Id {
    return tree.add(parent, name, attrs, .dir);
}

/// `source` is not copied. See `Source`.
pub fn addFile(tree: *Tree, parent: Id, name: []const u8, source: Source, attrs: Attrs) AddError!Id {
    const kept: Source = switch (source) {
        .bytes => source,
        .path => |p| .{ .path = .{
            .dir = p.dir,
            .sub_path = try tree.arena.allocator().dupe(u8, p.sub_path),
        } },
    };
    return tree.add(parent, name, attrs, .{ .file = kept });
}

/// `target` is the path the link points to, stored as given.
pub fn addSymlink(tree: *Tree, parent: Id, name: []const u8, target: []const u8, attrs: Attrs) AddError!Id {
    if (target.len == 0 or std.mem.indexOfScalar(u8, target, 0) != null) return error.InvalidSymlinkTarget;
    return tree.add(parent, name, attrs, .{ .symlink = try tree.arena.allocator().dupe(u8, target) });
}

fn add(tree: *Tree, parent: Id, name: []const u8, attrs: Attrs, kind: Node.Kind) AddError!Id {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidName;
    if (std.mem.indexOfAny(u8, name, "/\x00") != null) return error.InvalidName;
    if (tree.node(parent).kind != .dir) return error.NotADirectory;
    const id: Id = @fromBackingInt(@intCast(tree.nodes.items.len));
    try tree.nodes.append(tree.arena.child_allocator, .{
        .parent = parent,
        .name = try tree.arena.allocator().dupe(u8, name),
        .attrs = attrs,
        .kind = kind,
    });
    return id;
}

/// The path of an entry from the root, with '/' between names. Empty for
/// the root. Caller frees.
pub fn pathAlloc(tree: *const Tree, gpa: std.mem.Allocator, id: Id) error{OutOfMemory}![]u8 {
    var len: usize = 0;
    var at = id;
    while (at != .root) : (at = tree.node(at).parent) {
        len += tree.node(at).name.len + @intFromBool(len != 0);
    }
    const path = try gpa.alloc(u8, len);
    at = id;
    while (at != .root) : (at = tree.node(at).parent) {
        const name = tree.node(at).name;
        if (len != path.len) {
            len -= 1;
            path[len] = '/';
        }
        len -= name.len;
        @memcpy(path[len..][0..name.len], name);
    }
    return path;
}

pub const LoadOptions = struct {
    /// The owner and group given to every entry. The host's own IDs are
    /// not used, so the volume does not depend on who built it.
    uid: u32 = unknown_id,
    gid: u32 = unknown_id,
};

pub const LoadError = AddError || std.Io.Dir.Iterator.Error || std.Io.Dir.StatFileError ||
    std.Io.Dir.OpenError || std.Io.Dir.ReadLinkError || error{
    /// The directory holds something other than folders, regular files
    /// and symbolic links, such as a socket or a device.
    UnsupportedFileType,
};

/// Load the contents of `dir`, which must be open for iteration, as the
/// root of a new tree. Entries are added in byte order of their names, so
/// the result does not depend on the order the host lists them in.
/// Symbolic links are kept as links and never followed. Modes come from
/// the host, where it has them, except that every link gets mode 0755.
///
/// Regular files are not read here. Each one becomes a `Source.path` under
/// `dir`, so `dir` must stay open until the volume is written.
pub fn fromDir(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, options: LoadOptions) LoadError!Tree {
    var tree: Tree = try .init(gpa);
    errdefer tree.deinit();
    const stat = try dir.stat(io);
    tree.setRootAttrs(attrsOf(stat, options));
    try tree.loadEntries(io, dir, dir, .root, "", options);
    return tree;
}

/// Load the contents of `dir`, which must be open for iteration, into a
/// new folder named `name` under `parent`. The folder takes the mode of
/// `dir` itself. Everything else is as `fromDir` does it, and `dir` must
/// stay open until the volume is written. Use it to put a directory from
/// disk beside other entries, such as an app bundle beside a link to
/// /Applications.
pub fn addFromDir(
    tree: *Tree,
    io: std.Io,
    parent: Id,
    name: []const u8,
    dir: std.Io.Dir,
    options: LoadOptions,
) LoadError!Id {
    const stat = try dir.stat(io);
    const id = try tree.addDir(parent, name, attrsOf(stat, options));
    try tree.loadEntries(io, dir, dir, id, "", options);
    return id;
}

fn loadEntries(
    tree: *Tree,
    io: std.Io,
    root: std.Io.Dir,
    dir: std.Io.Dir,
    parent: Id,
    prefix: []const u8,
    options: LoadOptions,
) LoadError!void {
    const gpa = tree.arena.child_allocator;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        try names.append(scratch.allocator(), try scratch.allocator().dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, nameLessThan);

    for (names.items) |name| {
        const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
        const attrs = attrsOf(stat, options);
        const sub_path = if (prefix.len == 0)
            name
        else
            try std.mem.concat(scratch.allocator(), u8, &.{ prefix, "/", name });
        switch (stat.kind) {
            .directory => {
                const id = try tree.addDir(parent, name, attrs);
                var sub = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
                defer sub.close(io);
                try tree.loadEntries(io, root, sub, id, sub_path, options);
            },
            .file => _ = try tree.addFile(parent, name, .{ .path = .{ .dir = root, .sub_path = sub_path } }, attrs),
            .sym_link => {
                var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const len = try dir.readLink(io, name, &buf);
                _ = try tree.addSymlink(parent, name, buf[0..len], attrs);
            },
            else => return error.UnsupportedFileType,
        }
    }
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn attrsOf(stat: std.Io.File.Stat, options: LoadOptions) Attrs {
    const Permissions = std.Io.File.Permissions;
    const mode: u12 = switch (stat.kind) {
        // A link's own mode means nothing, and hosts disagree about it:
        // Linux reports 0777 for every link, macOS makes them 0755.
        .sym_link => Attrs.symlink.mode,
        else => if (@hasDecl(Permissions, "toMode"))
            @truncate(stat.permissions.toMode())
        else if (stat.kind == .directory)
            // The host has no POSIX modes.
            Attrs.dir.mode
        else
            Attrs.file.mode,
    };
    return .{ .mode = mode, .uid = options.uid, .gid = options.gid };
}

const testing = std.testing;

test "a new tree is a root folder with mode 0755 and unknown owner" {
    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 1), tree.nodes.items.len);
    const root = tree.node(.root);
    try testing.expect(root.kind == .dir);
    try testing.expectEqual(@as(u12, 0o755), root.attrs.mode);
    try testing.expectEqual(@as(u32, 99), root.attrs.uid);
    try testing.expectEqual(@as(u32, 99), root.attrs.gid);
}

test "entries keep the order they were added in" {
    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    const app = try tree.addDir(.root, "Demo.app", .dir);
    const contents = try tree.addDir(app, "Contents", .dir);
    const exe = try tree.addFile(contents, "demo", .{ .bytes = "\xcf\xfa\xed\xfe" }, .executable);
    const link = try tree.addSymlink(.root, "Applications", "/Applications", .symlink);

    try testing.expectEqual(@as(u32, 1), @backingInt(app));
    try testing.expectEqual(@as(u32, 2), @backingInt(contents));
    try testing.expectEqual(@as(u32, 3), @backingInt(exe));
    try testing.expectEqual(@as(u32, 4), @backingInt(link));

    try testing.expectEqual(contents, tree.node(exe).parent);
    try testing.expectEqualStrings("demo", tree.node(exe).name);
    try testing.expectEqual(@as(u12, 0o755), tree.node(exe).attrs.mode);
    try testing.expectEqualStrings("\xcf\xfa\xed\xfe", tree.node(exe).kind.file.bytes);
    try testing.expectEqualStrings("/Applications", tree.node(link).kind.symlink);
}

test "names and symlink targets are copied" {
    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    var name = "notes".*;
    var target = "there".*;
    const file = try tree.addFile(.root, &name, .{ .bytes = "" }, .file);
    const link = try tree.addSymlink(.root, "link", &target, .symlink);
    @memset(&name, 'x');
    @memset(&target, 'x');
    try testing.expectEqualStrings("notes", tree.node(file).name);
    try testing.expectEqualStrings("there", tree.node(link).kind.symlink);
}

test "rejects names that cannot be a path component" {
    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    for ([_][]const u8{ "", ".", "..", "a/b", "a\x00b" }) |name| {
        try testing.expectError(error.InvalidName, tree.addDir(.root, name, .dir));
        try testing.expectError(error.InvalidName, tree.addFile(.root, name, .{ .bytes = "" }, .file));
        try testing.expectError(error.InvalidName, tree.addSymlink(.root, name, "x", .symlink));
    }
    try testing.expectEqual(@as(usize, 1), tree.nodes.items.len);
}

test "rejects an empty symlink target and one with a NUL" {
    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    try testing.expectError(error.InvalidSymlinkTarget, tree.addSymlink(.root, "a", "", .symlink));
    try testing.expectError(error.InvalidSymlinkTarget, tree.addSymlink(.root, "a", "x\x00y", .symlink));
}

test "only folders take children" {
    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    const file = try tree.addFile(.root, "file", .{ .bytes = "" }, .file);
    const link = try tree.addSymlink(.root, "link", "file", .symlink);
    try testing.expectError(error.NotADirectory, tree.addDir(file, "x", .dir));
    try testing.expectError(error.NotADirectory, tree.addFile(link, "x", .{ .bytes = "" }, .file));
}

test "pathAlloc joins names from the root" {
    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    const a = try tree.addDir(.root, "a", .dir);
    const b = try tree.addDir(a, "bb", .dir);
    const c = try tree.addFile(b, "ccc", .{ .bytes = "" }, .file);

    const root_path = try tree.pathAlloc(testing.allocator, .root);
    defer testing.allocator.free(root_path);
    try testing.expectEqualStrings("", root_path);
    const a_path = try tree.pathAlloc(testing.allocator, a);
    defer testing.allocator.free(a_path);
    try testing.expectEqualStrings("a", a_path);
    const c_path = try tree.pathAlloc(testing.allocator, c);
    defer testing.allocator.free(c_path);
    try testing.expectEqualStrings("a/bb/ccc", c_path);
}

test "fromDir loads a directory sorted by name, without following links" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Created out of order on purpose.
    try tmp.dir.createDirPath(io, "zeta/inner");
    try tmp.dir.writeFile(io, .{ .sub_path = "zeta/inner/deep.txt", .data = "deep" });
    try tmp.dir.writeFile(io, .{ .sub_path = "beta.txt", .data = "beta" });
    try tmp.dir.createDir(io, "empty", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "Alpha", .data = "" });
    try tmp.dir.symLink(io, "zeta", "link-to-dir", .{ .is_directory = true });
    try tmp.dir.symLink(io, "missing/target", "dangling", .{});

    var tree = try fromDir(testing.allocator, io, tmp.dir, .{ .uid = 501, .gid = 20 });
    defer tree.deinit();

    // Byte order: upper case sorts before lower case.
    const want = [_][]const u8{
        "Alpha",
        "beta.txt",
        "dangling",
        "empty",
        "link-to-dir",
        "zeta",
        "zeta/inner",
        "zeta/inner/deep.txt",
    };
    try testing.expectEqual(want.len + 1, tree.nodes.items.len);
    for (want, 1..) |path, i| {
        const got = try tree.pathAlloc(testing.allocator, @fromBackingInt(@intCast(i)));
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(path, got);
        try testing.expectEqual(@as(u32, 501), tree.nodes.items[i].attrs.uid);
        try testing.expectEqual(@as(u32, 20), tree.nodes.items[i].attrs.gid);
    }

    try testing.expectEqualStrings("Alpha", tree.nodes.items[1].kind.file.path.sub_path);
    try testing.expectEqualStrings("missing/target", tree.nodes.items[3].kind.symlink);
    // Links get mode 0755 on every host. Linux would say 0777.
    try testing.expectEqual(@as(u12, 0o755), tree.nodes.items[3].attrs.mode);
    try testing.expectEqual(@as(u12, 0o755), tree.nodes.items[5].attrs.mode);
    try testing.expect(tree.nodes.items[4].kind == .dir);
    // A link to a directory stays a link. Its target is not walked.
    try testing.expectEqualStrings("zeta", tree.nodes.items[5].kind.symlink);
    try testing.expect(tree.nodes.items[6].kind == .dir);
    try testing.expectEqualStrings("zeta/inner/deep.txt", tree.nodes.items[8].kind.file.path.sub_path);
}

test "fromDir takes modes from the host" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const exe = try tmp.dir.createFile(io, "tool", .{ .permissions = .fromMode(0o755) });
    exe.close(io);
    const private = try tmp.dir.createFile(io, "secret", .{ .permissions = .fromMode(0o600) });
    private.close(io);
    try tmp.dir.createDir(io, "closed", .fromMode(0o700));
    // Creation modes pass through the umask, so set them outright.
    try tmp.dir.setFilePermissions(io, "tool", .fromMode(0o755), .{});
    try tmp.dir.setFilePermissions(io, "secret", .fromMode(0o600), .{});
    try tmp.dir.setFilePermissions(io, "closed", .fromMode(0o700), .{});
    try tmp.dir.setPermissions(io, .fromMode(0o750));

    var tree = try fromDir(testing.allocator, io, tmp.dir, .{});
    defer tree.deinit();
    try testing.expectEqual(@as(u12, 0o750), tree.node(.root).attrs.mode);
    try testing.expectEqualStrings("closed", tree.nodes.items[1].name);
    try testing.expectEqual(@as(u12, 0o700), tree.nodes.items[1].attrs.mode);
    try testing.expectEqualStrings("secret", tree.nodes.items[2].name);
    try testing.expectEqual(@as(u12, 0o600), tree.nodes.items[2].attrs.mode);
    try testing.expectEqualStrings("tool", tree.nodes.items[3].name);
    try testing.expectEqual(@as(u12, 0o755), tree.nodes.items[3].attrs.mode);
    try testing.expectEqual(@as(u32, 99), tree.nodes.items[3].attrs.uid);

    // Let cleanup back in.
    try tmp.dir.setPermissions(io, .fromMode(0o755));
}

test "addFromDir loads a directory as a named folder beside other entries" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Contents/MacOS");
    try tmp.dir.writeFile(io, .{ .sub_path = "Contents/MacOS/demo", .data = "exe" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Contents/Info.plist", .data = "<plist/>" });
    try tmp.dir.symLink(io, "MacOS/demo", "Contents/Current", .{});

    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    const readme = try tree.addFile(.root, "README", .{ .bytes = "hi" }, .file);
    const app = try tree.addFromDir(io, .root, "Demo.app", tmp.dir, .{ .uid = 501, .gid = 20 });
    const link = try tree.addSymlink(.root, "Applications", "/Applications", .symlink);

    try testing.expectEqual(@as(u32, 1), @backingInt(readme));
    try testing.expectEqual(@as(u32, 2), @backingInt(app));
    try testing.expectEqual(@as(u32, 8), @backingInt(link));
    try testing.expect(tree.node(app).kind == .dir);
    try testing.expectEqual(Id.root, tree.node(app).parent);
    try testing.expectEqual(@as(u32, 501), tree.node(app).attrs.uid);

    const want = [_][]const u8{
        "Demo.app",
        "Demo.app/Contents",
        "Demo.app/Contents/Current",
        "Demo.app/Contents/Info.plist",
        "Demo.app/Contents/MacOS",
        "Demo.app/Contents/MacOS/demo",
    };
    for (want, 2..) |path, i| {
        const got = try tree.pathAlloc(testing.allocator, @fromBackingInt(@intCast(i)));
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(path, got);
    }
    try testing.expectEqualStrings("MacOS/demo", tree.nodes.items[4].kind.symlink);
    // File paths are relative to the loaded directory, not to the tree.
    const plist = tree.nodes.items[5].kind.file.path;
    try testing.expectEqual(tmp.dir.handle, plist.dir.handle);
    try testing.expectEqualStrings("Contents/Info.plist", plist.sub_path);
    try testing.expectEqualStrings("Contents/MacOS/demo", tree.nodes.items[7].kind.file.path.sub_path);
}

test "addFromDir takes the folder's own mode from the host" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(io, .fromMode(0o750));
    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    const app = try tree.addFromDir(io, .root, "Demo.app", tmp.dir, .{});
    try testing.expectEqual(@as(u12, 0o750), tree.node(app).attrs.mode);
    try tmp.dir.setPermissions(io, .fromMode(0o755));
}

test "addFromDir checks the name and the parent like addDir" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var tree: Tree = try .init(testing.allocator);
    defer tree.deinit();
    const file = try tree.addFile(.root, "file", .{ .bytes = "" }, .file);
    try testing.expectError(error.InvalidName, tree.addFromDir(testing.io, .root, "a/b", tmp.dir, .{}));
    try testing.expectError(error.NotADirectory, tree.addFromDir(testing.io, file, "x", tmp.dir, .{}));
    try testing.expectEqual(@as(usize, 2), tree.nodes.items.len);
}

test "fromDir of an empty directory is just the root" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var tree = try fromDir(testing.allocator, testing.io, tmp.dir, .{});
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 1), tree.nodes.items.len);
}
