// SPDX-License-Identifier: Apache-2.0

//! The macpack commands. Each one checks its inputs before it creates any
//! output, then writes the output to a temporary file that replaces the
//! output path only once it is complete. A failed run leaves no output.
//!
//! Each command returns the process exit status: 0 on success and 1 on
//! failure, after writing the reason to `Context.stderr`.

const std = @import("std");
const macpack = @import("macpack");
const args = @import("args.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Context = struct {
    io: Io,
    gpa: Allocator,
    /// Paths are relative to this directory.
    cwd: Io.Dir,
    /// Where error messages go.
    stderr: *Io.Writer,
};

/// The most a thin slice may be. Real app binaries are far smaller.
const max_slice_size = 1 << 30;

pub fn fat(ctx: Context, a: args.Fat) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const thin = arena.alloc([]const u8, a.inputs.len) catch return outOfMemory(ctx, "fat");
    for (a.inputs, thin) |path, *data| {
        data.* = ctx.cwd.readFileAlloc(ctx.io, path, arena, .limited(max_slice_size)) catch |err|
            return fail(ctx, "fat", "cannot read {s}: {t}", .{ path, err });
        _ = macpack.fat.inspect(data.*) catch
            return fail(ctx, "fat", "{s} is not a thin 64-bit Mach-O file", .{path});
    }
    _ = macpack.fat.plan(thin) catch |err|
        return fail(ctx, "fat", "cannot merge the inputs: {t}", .{err});

    const Merge = struct {
        thin: []const []const u8,
        pub fn write(m: @This(), w: *Io.Writer) !void {
            try macpack.fat.merge(w, m.thin);
        }
    };
    return writeOutput(ctx, "fat", a.output, .executable_file, Merge{ .thin = thin }, "cannot merge the inputs");
}

pub fn zip(ctx: Context, a: args.Zip) u8 {
    var dir = ctx.cwd.openDir(ctx.io, a.dir, .{ .iterate = true }) catch |err|
        return fail(ctx, "zip", "cannot open {s}: {t}", .{ a.dir, err });
    defer dir.close(ctx.io);

    const Zip = struct {
        ctx: Context,
        dir: Io.Dir,
        prefix: []const u8,
        pub fn write(z: @This(), w: *Io.Writer) !void {
            var zw: macpack.zip.Writer = try .init(z.ctx.gpa, w, .{});
            defer zw.deinit();
            try zw.addTree(z.ctx.io, z.dir, ".", z.prefix);
            try zw.finish();
        }
    };
    const source: Zip = .{ .ctx = ctx, .dir = dir, .prefix = a.prefix orelse defaultPrefix(a.dir) };
    var buf: [Io.Dir.max_path_bytes + 32]u8 = undefined;
    const what = std.fmt.bufPrint(&buf, "cannot zip {s}", .{a.dir}) catch "cannot zip the directory";
    return writeOutput(ctx, "zip", a.output, .default_file, source, what);
}

/// The base name of `dir`, or nothing for a name such as `.` that does
/// not name the directory, so its contents go at the top level.
fn defaultPrefix(dir: []const u8) []const u8 {
    const base = std.fs.path.basename(dir);
    if (std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return "";
    return base;
}

pub fn udif(ctx: Context, a: args.Udif) u8 {
    const volume = ctx.cwd.readFileAlloc(ctx.io, a.volume, ctx.gpa, .unlimited) catch |err|
        return fail(ctx, "udif", "cannot read {s}: {t}", .{ a.volume, err });
    defer ctx.gpa.free(volume);
    macpack.udif.validate(volume, .{}) catch |err|
        return fail(ctx, "udif", "{s} is not a usable volume: {t}", .{ a.volume, err });

    const Image = struct {
        gpa: Allocator,
        volume: []const u8,
        pub fn write(i: @This(), w: *Io.Writer) !void {
            try macpack.udif.write(i.gpa, w, i.volume, .{});
        }
    };
    return writeOutput(ctx, "udif", a.output, .default_file, Image{ .gpa = ctx.gpa, .volume = volume }, "cannot make the image");
}

pub fn dmg(ctx: Context, a: args.Dmg) u8 {
    var app = ctx.cwd.openDir(ctx.io, a.app, .{ .iterate = true }) catch |err|
        return fail(ctx, "dmg", "cannot open {s}: {t}", .{ a.app, err });
    defer app.close(ctx.io);
    const app_name = a.app_name orelse defaultPrefix(a.app);
    if (app_name.len == 0) return fail(ctx, "dmg", "'{s}' does not name the app. Pass --app-name.", .{a.app});

    // Loading the app and planning the volume finds every problem with
    // them, so a failure here leaves no output behind.
    var diagnostic: macpack.dmg.Diagnostic = .{};
    var image: macpack.dmg.Image = macpack.dmg.Image.init(ctx.gpa, ctx.io, app, .{
        .volume_name = a.volume_name,
        .app_name = app_name,
        .applications_link = a.applications_link,
        .diagnostic = &diagnostic,
    }) catch |err| {
        if (err == error.OutOfMemory) return outOfMemory(ctx, "dmg");
        if (diagnostic.path()) |path| return fail(ctx, "dmg", "cannot put {s} on a volume: {t}: {s}", .{ a.app, err, path });
        return fail(ctx, "dmg", "cannot put {s} on a volume: {t}", .{ a.app, err });
    };
    defer image.deinit();

    const Image = struct {
        io: Io,
        image: *const macpack.dmg.Image,
        pub fn write(i: @This(), w: *Io.Writer) !void {
            try i.image.write(i.io, w);
        }
    };
    return writeOutput(ctx, "dmg", a.output, .default_file, Image{ .io = ctx.io, .image = &image }, "cannot make the image");
}

/// Write the output that `source.write` produces to a temporary file next
/// to `path`, then rename it over `path`. On any failure the temporary file
/// is removed and `path` is left as it was. `what` starts the message for
/// a failure in `source.write` itself.
fn writeOutput(ctx: Context, command: []const u8, path: []const u8, permissions: Io.File.Permissions, source: anytype, what: []const u8) u8 {
    var atomic = ctx.cwd.createFileAtomic(ctx.io, path, .{ .permissions = permissions, .replace = true }) catch |err|
        return fail(ctx, command, "cannot create {s}: {t}", .{ path, err });
    defer atomic.deinit(ctx.io);

    var buf: [64 * 1024]u8 = undefined;
    var fw = atomic.file.writer(ctx.io, &buf);
    source.write(&fw.interface) catch |err| switch (err) {
        error.WriteFailed => return fail(ctx, command, "cannot write {s}: {t}", .{ path, fw.err orelse err }),
        else => |e| return fail(ctx, command, "{s}: {t}", .{ what, e }),
    };
    fw.interface.flush() catch |err|
        return fail(ctx, command, "cannot write {s}: {t}", .{ path, fw.err orelse err });
    atomic.replace(ctx.io) catch |err|
        return fail(ctx, command, "cannot create {s}: {t}", .{ path, err });
    return 0;
}

fn fail(ctx: Context, command: []const u8, comptime fmt: []const u8, fmt_args: anytype) u8 {
    ctx.stderr.print("macpack {s}: " ++ fmt ++ "\n", .{command} ++ fmt_args) catch {};
    return 1;
}

fn outOfMemory(ctx: Context, command: []const u8) u8 {
    return fail(ctx, command, "out of memory", .{});
}

const testing = std.testing;
const macho = std.macho;

/// A test directory, and a context whose error messages are kept.
const Fixture = struct {
    tmp: testing.TmpDir,
    stderr: Io.Writer.Allocating,

    fn init() Fixture {
        return .{ .tmp = testing.tmpDir(.{}), .stderr = .init(testing.allocator) };
    }

    fn deinit(f: *Fixture) void {
        f.stderr.deinit();
        f.tmp.cleanup();
    }

    fn context(f: *Fixture) Context {
        return .{ .io = testing.io, .gpa = testing.allocator, .cwd = f.tmp.dir, .stderr = &f.stderr.writer };
    }

    fn write(f: *Fixture, path: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn read(f: *Fixture, path: []const u8) ![]u8 {
        return f.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .unlimited);
    }

    /// The names in the test directory, sorted and joined by spaces.
    fn listing(f: *Fixture, buf: []u8) ![]const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |n| testing.allocator.free(n);
            names.deinit(testing.allocator);
        }
        var dir = try f.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        while (try it.next(testing.io)) |entry| {
            try names.append(testing.allocator, try testing.allocator.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lessThan);
        var w: Io.Writer = .fixed(buf);
        for (names.items, 0..) |n, i| {
            if (i > 0) try w.writeByte(' ');
            try w.writeAll(n);
        }
        return w.buffered();
    }

    fn expectListing(f: *Fixture, expected: []const u8) !void {
        var buf: [256]u8 = undefined;
        try testing.expectEqualStrings(expected, try f.listing(&buf));
    }

    fn expectError(f: *Fixture, expected: []const u8) !void {
        try testing.expectEqualStrings(expected, f.stderr.written());
    }
};

/// A fake thin Mach-O: a header followed by `byte` repeated.
fn fakeThin(buf: []u8, cputype: macho.cpu_type_t, cpusubtype: macho.cpu_subtype_t, byte: u8) []u8 {
    @memset(buf, byte);
    std.mem.writeInt(u32, buf[0..4], macho.MH_MAGIC_64, .little);
    std.mem.writeInt(macho.cpu_type_t, buf[4..8], cputype, .little);
    std.mem.writeInt(macho.cpu_subtype_t, buf[8..12], cpusubtype, .little);
    return buf;
}

fn writeThinPair(f: *Fixture) !struct { [100]u8, [200]u8 } {
    var arm: [100]u8 = undefined;
    var x86: [200]u8 = undefined;
    try f.write("arm64", fakeThin(&arm, macho.CPU_TYPE_ARM64, 0, 0xaa));
    try f.write("x86_64", fakeThin(&x86, macho.CPU_TYPE_X86_64, 3, 0xbb));
    return .{ arm, x86 };
}

test "fat writes the merged binary with execute permission" {
    var f: Fixture = .init();
    defer f.deinit();
    const arm, const x86 = try writeThinPair(&f);

    try testing.expectEqual(0, fat(f.context(), .{ .output = "universal", .inputs = &.{ "arm64", "x86_64" } }));
    try f.expectError("");

    var expected: Io.Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    try macpack.fat.merge(&expected.writer, &.{ &arm, &x86 });
    const got = try f.read("universal");
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, expected.written(), got);

    if (Io.File.Permissions.has_executable_bit) {
        const stat = try f.tmp.dir.statFile(testing.io, "universal", .{});
        try testing.expect(stat.permissions.toMode() & 0o100 != 0);
    }
    try f.expectListing("arm64 universal x86_64");
}

test "fat with a bad input fails and writes nothing" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.write("notes.txt", "not a Mach-O file");
    _ = try writeThinPair(&f);

    try testing.expectEqual(1, fat(f.context(), .{ .output = "universal", .inputs = &.{ "arm64", "notes.txt" } }));
    try f.expectError("macpack fat: notes.txt is not a thin 64-bit Mach-O file\n");
    try f.expectListing("arm64 notes.txt x86_64");
}

test "fat with two slices of one architecture fails" {
    var f: Fixture = .init();
    defer f.deinit();
    _ = try writeThinPair(&f);

    try testing.expectEqual(1, fat(f.context(), .{ .output = "universal", .inputs = &.{ "arm64", "arm64" } }));
    try f.expectError("macpack fat: cannot merge the inputs: DuplicateArchitecture\n");
    try f.expectListing("arm64 x86_64");
}

test "fat with a missing input fails and writes nothing" {
    var f: Fixture = .init();
    defer f.deinit();
    _ = try writeThinPair(&f);

    try testing.expectEqual(1, fat(f.context(), .{ .output = "universal", .inputs = &.{ "arm64", "missing" } }));
    try f.expectError("macpack fat: cannot read missing: FileNotFound\n");
    try f.expectListing("arm64 x86_64");
}

test "a failed run leaves an existing output alone" {
    var f: Fixture = .init();
    defer f.deinit();
    _ = try writeThinPair(&f);
    try f.write("universal", "the previous build");

    try testing.expectEqual(1, fat(f.context(), .{ .output = "universal", .inputs = &.{ "arm64", "missing" } }));
    const kept = try f.read("universal");
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("the previous build", kept);
}

test "a successful run replaces an existing output" {
    var f: Fixture = .init();
    defer f.deinit();
    _ = try writeThinPair(&f);
    try f.write("universal", "the previous build");

    try testing.expectEqual(0, fat(f.context(), .{ .output = "universal", .inputs = &.{ "arm64", "x86_64" } }));
    const got = try f.read("universal");
    defer testing.allocator.free(got);
    try testing.expectEqual(macho.FAT_MAGIC, std.mem.readInt(u32, got[0..4], .big));
    try f.expectListing("arm64 universal x86_64");
}

test "an output in a missing directory fails" {
    var f: Fixture = .init();
    defer f.deinit();
    _ = try writeThinPair(&f);

    try testing.expectEqual(1, fat(f.context(), .{ .output = "no/such/dir/universal", .inputs = &.{"arm64"} }));
    try f.expectError("macpack fat: cannot create no/such/dir/universal: FileNotFound\n");
    try f.expectListing("arm64 x86_64");
}

/// Make App.app with a file, an executable and a symlink.
fn writeApp(f: *Fixture) !void {
    const io = testing.io;
    try f.tmp.dir.createDirPath(io, "build/App.app/Contents/MacOS");
    try f.write("build/App.app/Contents/Info.plist", "plist");
    try f.tmp.dir.writeFile(io, .{
        .sub_path = "build/App.app/Contents/MacOS/app",
        .data = "binary",
        .flags = .{ .permissions = .executable_file },
    });
    try f.tmp.dir.symLink(io, "app", "build/App.app/Contents/MacOS/alias", .{});
}

/// The names and contents of the entries in the zip at `path`, one per
/// line, as "name" for directories and "name=data" otherwise.
fn zipListing(f: *Fixture, path: []const u8, out: *Io.Writer) !void {
    const io = testing.io;
    const file = try f.tmp.dir.openFile(io, path, .{});
    defer file.close(io);
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var it = try std.zip.Iterator.init(&reader);
    while (try it.next()) |entry| {
        var name_buf: [256]u8 = undefined;
        const name = try entry.getFilename(&reader, &name_buf, .{});
        try out.writeAll(name);
        if (!std.mem.endsWith(u8, name, "/")) {
            try out.writeByte('=');
            try entry.extractTo(&reader, out);
        }
        try out.writeByte('\n');
    }
}

fn expectZip(f: *Fixture, path: []const u8, expected: []const u8) !void {
    var got: Io.Writer.Allocating = .init(testing.allocator);
    defer got.deinit();
    try zipListing(f, path, &got.writer);
    try testing.expectEqualStrings(expected, got.written());
}

test "zip puts the tree under its base name by default" {
    var f: Fixture = .init();
    defer f.deinit();
    try writeApp(&f);

    try testing.expectEqual(0, zip(f.context(), .{ .output = "App.zip", .dir = "build/App.app/" }));
    try f.expectError("");
    try expectZip(&f, "App.zip",
        \\App.app/
        \\App.app/Contents/
        \\App.app/Contents/Info.plist=plist
        \\App.app/Contents/MacOS/
        \\App.app/Contents/MacOS/alias=app
        \\App.app/Contents/MacOS/app=binary
        \\
    );
    try f.expectListing("App.zip build");
}

test "zip puts the tree under a prefix, or at the top level for an empty one" {
    var f: Fixture = .init();
    defer f.deinit();
    try writeApp(&f);

    try testing.expectEqual(0, zip(f.context(), .{ .output = "named.zip", .prefix = "Other.app", .dir = "build/App.app" }));
    try expectZip(&f, "named.zip",
        \\Other.app/
        \\Other.app/Contents/
        \\Other.app/Contents/Info.plist=plist
        \\Other.app/Contents/MacOS/
        \\Other.app/Contents/MacOS/alias=app
        \\Other.app/Contents/MacOS/app=binary
        \\
    );

    try testing.expectEqual(0, zip(f.context(), .{ .output = "top.zip", .prefix = "", .dir = "build/App.app" }));
    try expectZip(&f, "top.zip",
        \\Contents/
        \\Contents/Info.plist=plist
        \\Contents/MacOS/
        \\Contents/MacOS/alias=app
        \\Contents/MacOS/app=binary
        \\
    );
}

test "zip of . puts the contents at the top level" {
    var f: Fixture = .init();
    defer f.deinit();
    try writeApp(&f);
    const io = testing.io;
    var app = try f.tmp.dir.openDir(io, "build/App.app", .{});
    defer app.close(io);

    var ctx = f.context();
    ctx.cwd = app;
    try testing.expectEqual(0, zip(ctx, .{ .output = "../../top.zip", .dir = "." }));
    try expectZip(&f, "top.zip",
        \\Contents/
        \\Contents/Info.plist=plist
        \\Contents/MacOS/
        \\Contents/MacOS/alias=app
        \\Contents/MacOS/app=binary
        \\
    );
}

test "zip of a missing directory fails and writes nothing" {
    var f: Fixture = .init();
    defer f.deinit();

    try testing.expectEqual(1, zip(f.context(), .{ .output = "App.zip", .dir = "App.app" }));
    try f.expectError("macpack zip: cannot open App.app: FileNotFound\n");
    try f.expectListing("");
}

test "zip of a file fails and writes nothing" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.write("file", "data");

    try testing.expectEqual(1, zip(f.context(), .{ .output = "App.zip", .dir = "file" }));
    try f.expectError("macpack zip: cannot open file: NotDir\n");
    try f.expectListing("file");
}

test "zip with a bad prefix fails and leaves no partial archive" {
    var f: Fixture = .init();
    defer f.deinit();
    try writeApp(&f);

    try testing.expectEqual(1, zip(f.context(), .{ .output = "App.zip", .prefix = "../App.app", .dir = "build/App.app" }));
    try f.expectError("macpack zip: cannot zip build/App.app: InvalidName\n");
    try f.expectListing("build");
}

test "udif writes the UDZO image of the volume" {
    var f: Fixture = .init();
    defer f.deinit();
    const volume: [4 * 512]u8 = @splat(0x5a);
    try f.write("volume.hfs", &volume);

    try testing.expectEqual(0, udif(f.context(), .{ .output = "App.dmg", .volume = "volume.hfs" }));
    try f.expectError("");

    var expected: Io.Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    try macpack.udif.write(testing.allocator, &expected.writer, &volume, .{});
    const got = try f.read("App.dmg");
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, expected.written(), got);
}

test "udif with a volume that is not whole sectors fails and writes nothing" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.write("volume.hfs", "short");

    try testing.expectEqual(1, udif(f.context(), .{ .output = "App.dmg", .volume = "volume.hfs" }));
    try f.expectError("macpack udif: volume.hfs is not a usable volume: NotSectorAligned\n");
    try f.expectListing("volume.hfs");
}

test "udif with a missing volume fails" {
    var f: Fixture = .init();
    defer f.deinit();

    try testing.expectEqual(1, udif(f.context(), .{ .output = "App.dmg", .volume = "volume.hfs" }));
    try f.expectError("macpack udif: cannot read volume.hfs: FileNotFound\n");
    try f.expectListing("");
}

/// The disk image `dmg.create` makes of `app_path` with `options`.
fn expectedDmg(f: *Fixture, app_path: []const u8, options: macpack.dmg.Options) ![]u8 {
    var app = try f.tmp.dir.openDir(testing.io, app_path, .{ .iterate = true });
    defer app.close(testing.io);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try macpack.dmg.create(testing.allocator, testing.io, &out.writer, app, options);
    return out.toOwnedSlice();
}

fn expectFile(f: *Fixture, path: []const u8, expected: []const u8) !void {
    const got = try f.read(path);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, expected, got);
}

test "dmg writes a disk image of the app under its base name" {
    var f: Fixture = .init();
    defer f.deinit();
    try writeApp(&f);

    try testing.expectEqual(0, dmg(f.context(), .{ .output = "App.dmg", .volume_name = "App", .app = "build/App.app/" }));
    try f.expectError("");
    const expected = try expectedDmg(&f, "build/App.app", .{ .volume_name = "App", .app_name = "App.app" });
    defer testing.allocator.free(expected);
    try expectFile(&f, "App.dmg", expected);
    try f.expectListing("App.dmg build");
}

test "dmg takes another app name and can leave out the Applications link" {
    var f: Fixture = .init();
    defer f.deinit();
    try writeApp(&f);

    try testing.expectEqual(0, dmg(f.context(), .{
        .output = "Other.dmg",
        .volume_name = "Other",
        .app_name = "Other.app",
        .applications_link = false,
        .app = "build/App.app",
    }));
    try f.expectError("");
    const expected = try expectedDmg(&f, "build/App.app", .{
        .volume_name = "Other",
        .app_name = "Other.app",
        .applications_link = false,
    });
    defer testing.allocator.free(expected);
    try expectFile(&f, "Other.dmg", expected);
}

test "dmg of a missing directory fails and writes nothing" {
    var f: Fixture = .init();
    defer f.deinit();

    try testing.expectEqual(1, dmg(f.context(), .{ .output = "App.dmg", .volume_name = "App", .app = "App.app" }));
    try f.expectError("macpack dmg: cannot open App.app: FileNotFound\n");
    try f.expectListing("");
}

test "dmg of a file fails and writes nothing" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.write("file", "data");

    try testing.expectEqual(1, dmg(f.context(), .{ .output = "App.dmg", .volume_name = "App", .app = "file" }));
    try f.expectError("macpack dmg: cannot open file: NotDir\n");
    try f.expectListing("file");
}

test "dmg of . needs an app name" {
    var f: Fixture = .init();
    defer f.deinit();
    try writeApp(&f);
    var app = try f.tmp.dir.openDir(testing.io, "build/App.app", .{});
    defer app.close(testing.io);
    var ctx = f.context();
    ctx.cwd = app;

    try testing.expectEqual(1, dmg(ctx, .{ .output = "../../App.dmg", .volume_name = "App", .app = "." }));
    try f.expectError("macpack dmg: '.' does not name the app. Pass --app-name.\n");
    try f.expectListing("build");

    try testing.expectEqual(0, dmg(ctx, .{ .output = "../../App.dmg", .volume_name = "App", .app_name = "App.app", .app = "." }));
    try f.expectListing("App.dmg build");
}

test "dmg with names that clash on HFS+ says which, and writes nothing" {
    var f: Fixture = .init();
    defer f.deinit();
    try writeApp(&f);
    try f.write("build/App.app/Contents/a.txt", "1");
    try f.write("build/App.app/Contents/A.txt", "2");
    // A case-insensitive host holds one file, and there is nothing to clash.
    const lower = try f.read("build/App.app/Contents/a.txt");
    defer testing.allocator.free(lower);
    if (std.mem.eql(u8, lower, "2")) return error.SkipZigTest;

    try testing.expectEqual(1, dmg(f.context(), .{ .output = "App.dmg", .volume_name = "App", .app = "build/App.app" }));
    try f.expectError("macpack dmg: cannot put build/App.app on a volume: DuplicateName: App.app/Contents/a.txt\n");
    try f.expectListing("build");
}

test "dmg with a bad volume name fails and writes nothing" {
    var f: Fixture = .init();
    defer f.deinit();
    try writeApp(&f);

    const long: [300]u8 = @splat('v');
    try testing.expectEqual(1, dmg(f.context(), .{ .output = "App.dmg", .volume_name = &long, .app = "build/App.app" }));
    try f.expectError("macpack dmg: cannot put build/App.app on a volume: NameTooLong\n");
    try f.expectListing("build");
}
