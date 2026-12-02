# macpack

Package macOS apps from any host, in pure Zig.

macpack turns a built `.app` into the artefacts you ship: a universal binary, a zip, and a compressed drag-to-install disk image. It needs no Apple tools, no shell scripts and no Mac, so `zig build` can produce a release from Linux. Code signing and notarization are left to [rcodesign](https://github.com/indygreg/apple-platform-rs).

macpack 0.1.0 is the first release. Universal binaries, zips, HFS+ volumes and drag-to-install disk images work today.

You can use macpack three ways: from `build.zig` through its build helpers, as the `macpack` command line tool, or as a Zig library. The sections after those two cover the library, one module at a time.

## From build.zig

Add macpack to your `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/yaklabco/macpack#v0.1.0
```

Then call the helpers from your `build.zig`. Each one adds a step that runs the `macpack` tool and returns its output as a `std.Build.LazyPath`, so the result is cached and can feed any other step. This example builds an app for both Mac architectures, merges them, lays out `Demo.app`, zips it and makes a disk image of it:

```zig
const std = @import("std");
const macpack = @import("macpack");

pub fn build(b: *std.Build) void {
    // The tool runs on the build machine, so give it no target.
    const dep = b.dependency("macpack", .{ .optimize = .ReleaseSafe });

    var thin: [2]std.Build.LazyPath = undefined;
    for ([_]std.Target.Cpu.Arch{ .aarch64, .x86_64 }, &thin) |arch, *bin| {
        const exe = b.addExecutable(.{
            .name = b.fmt("demo-{t}", .{arch}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .macos }),
                .optimize = .ReleaseSmall,
            }),
        });
        bin.* = exe.getEmittedBin();
    }
    const universal = macpack.addUniversal(b, dep, .{ .inputs = &thin, .name = "demo" });

    // A step of your own that lays out Demo.app around `universal`, as
    // Contents/MacOS/demo next to Contents/Info.plist.
    const app: std.Build.LazyPath = layOutApp(b, universal);

    const zip = macpack.addZip(b, dep, .{ .dir = app, .prefix = "Demo.app", .name = "Demo.zip" });
    b.getInstallStep().dependOn(&b.addInstallFile(zip, "Demo.zip").step);

    const dmg = macpack.addDmg(b, dep, .{
        .app = app,
        .app_name = "Demo.app",
        .volume_name = "Demo",
        .name = "Demo.dmg",
    });
    b.getInstallStep().dependOn(&b.addInstallFile(dmg, "Demo.dmg").step);
}
```

The helpers are:

- `addUniversal(b, dep, .{ .inputs, .name })` merges thin Mach-O files into a universal binary.
- `addZip(b, dep, .{ .dir, .prefix, .name })` zips a directory tree. Every entry goes under `prefix`, such as `"Demo.app"`. An empty prefix puts the tree's contents at the top level.
- `addUdif(b, dep, .{ .volume, .name })` wraps a raw disk volume in a UDZO disk image.
- `addDmg(b, dep, .{ .app, .app_name, .volume_name, .name })` makes a drag-to-install disk image of an app bundle, with a link to `/Applications` beside it. `app_name` is the app's name on the volume, such as `"Demo.app"`. Set `.applications_link = false` to leave the link out.

Every input is tracked, so a step reruns only when its inputs change. For `addZip` and `addDmg`, pass a directory that a build step generates, such as a `WriteFiles` or `Run` output. Its path changes whenever its contents do, so the output is cached. A directory in the source tree is read again on every build, because the build cannot see changes inside it.

[examples/consumer](examples/consumer/build.zig) is the full version of this example, including the step that lays out the bundle with a symlink in it. `zig build check-consumer` builds it. On macOS it checks the results with `lipo`, `ditto` and `hdiutil`, and runs the app from the extracted zip and from the mounted disk image.

## Command line

`zig build` installs the `macpack` tool to `zig-out/bin`.

```sh
macpack fat -o UTCBar utcbar-arm64 utcbar-x86_64          # universal binary
macpack zip -o UTCBar.zip UTCBar.app                      # zip, with UTCBar.app/ at the top
macpack udif -o UTCBar.dmg UTCBar.hfs                     # UDZO disk image of a raw volume
macpack dmg -o UTCBar.dmg --volume-name UTCBar UTCBar.app # drag-to-install disk image
```

`macpack zip` puts the entries under the directory's own name, as `ditto -c -k --keepParent` does. `--prefix <name>` picks another name, and `--prefix ''` puts the contents at the top level.

`macpack dmg` puts the app on the volume under the directory's own name. `--app-name <name>` picks another name, and `--no-applications-link` leaves out the link to `/Applications`.

Each command reads and checks its inputs first. It then writes the output to a temporary file and renames it into place once it is complete, so a failed run never leaves a partial file. The exit status is 0 on success, 1 on failure and 2 for a usage error. `macpack --help` and `macpack <command> --help` describe the options.

## Universal binaries

Merge thin 64-bit Mach-O files, one per architecture, into a universal binary:

```sh
macpack fat -o UTCBar utcbar-arm64 utcbar-x86_64
```

From Zig, `fat.merge` writes the same output to any `std.Io.Writer`:

```zig
const macpack = @import("macpack");
try macpack.fat.merge(writer, &.{ arm64_bytes, x86_64_bytes });
```

The output matches `lipo -create` byte for byte. Slices are ordered by alignment, x86_64 first, and placed on 4 KiB or 16 KiB (arm64) boundaries.

## Zip archives

`zip.Writer` zips an app bundle for notarization upload or download, as `ditto -c -k` does:

```zig
const macpack = @import("macpack");
var zw: macpack.zip.Writer = try .init(gpa, writer, .{});
defer zw.deinit();
try zw.addTree(io, std.Io.Dir.cwd(), "zig-out/UTCBar.app", "UTCBar.app");
try zw.finish();
```

Symlinks stay symlinks and executables keep their execute bit, so `ditto -x -k`, Archive Utility and `unzip` restore a working bundle. The same tree gives the same bytes: every entry gets one timestamp, 1980-01-01 00:00 unless you set `Options.timestamp`. Archives past 65,534 entries or 4 GiB are rejected, since zip64 is not supported yet.

`zig build check-zip` zips a sample app and checks it with `unzip`, plus `7z` on Linux or `ditto` and `zipinfo` on macOS. It fails if a tool is missing.

## HFS+ volumes

Build a raw HFS+ volume image, the file system inside a disk image, from a directory tree:

```zig
const hfsplus = @import("macpack").hfsplus;

var tree: hfsplus.Tree = try .init(gpa);
defer tree.deinit();
const app = try tree.addDir(.root, "UTCBar.app", .dir);
_ = try tree.addFile(app, "utcbar", .{ .bytes = exe }, .executable);
_ = try tree.addSymlink(.root, "Applications", "/Applications", .symlink);
try hfsplus.write(gpa, io, writer, &tree, .{ .volume_name = "UTCBar" });
```

`hfsplus.Tree.fromDir` loads a directory from disk instead, sorted by name and without following symbolic links. `Tree.addFromDir` loads one as a named folder beside other entries. The volume is plain HFS+: case-insensitive, no journal, 4 KiB blocks by default, and exactly as large as its contents unless you ask for free space. The same tree always gives the same bytes. Every date defaults to 2001-01-01 UTC and every owner to user 99, which macOS shows as whoever is looking.

Names are stored the way HFS+ keeps them: decomposed, and with a `:` stored as `/`. Two names in one folder that HFS+ would treat as the same name are an error, because the volume could hold only one of them. That covers names that differ only in case, and two spellings of one name, such as a precomposed and a decomposed "é". There are no resource forks, hard links or extended attributes.

`zig build check-hfsplus` writes sample volumes and has real tools judge them. On Linux it needs `fsck.hfsplus` (from hfsprogs, a build that accepts image files) and `7z`. On macOS it uses `hdiutil`, `fsck_hfs` and a read-only mount.

## Disk images

`udif.write` wraps a raw volume, such as an HFS+ volume, in a UDZO disk image: the compressed `.dmg` format that `hdiutil` makes and macOS mounts.

```zig
const macpack = @import("macpack");
try macpack.udif.write(gpa, writer, volume_bytes, .{});
```

The volume is compressed with zlib in 1 MiB chunks, and all-zero chunks take no space. The image has no partition map, as `hdiutil create -layout NONE` makes, and the same volume always gives the same bytes.

`zig build check-udif` checks sample images with 7z on Linux, which needs p7zip installed, and with `hdiutil verify` and `hdiutil attach` on macOS.

## Drag-to-install disk images

`dmg.create` turns a built app bundle into the `.dmg` you ship: an HFS+ volume holding the app and a link to `/Applications`, in a UDZO image. `macpack dmg` and `addDmg` do the same from the command line and from `build.zig`.

```zig
const macpack = @import("macpack");
var app = try std.Io.Dir.cwd().openDir(io, "zig-out/UTCBar.app", .{ .iterate = true });
defer app.close(io);
try macpack.dmg.create(gpa, io, writer, app, .{
    .volume_name = "UTCBar",
    .app_name = "UTCBar.app",
});
```

The app keeps its folders, symbolic links (such as a framework's `Versions/Current`), execute bits and `_CodeSignature` folder, which is where a bundle's signature lives. Extended attributes and resource forks are not kept, so a file that carries its signature in one, such as a signed script in `Contents/MacOS`, loses it. Set `applications_link = false` to leave the link out. The same app gives the same bytes: dates default to 2001-01-01 UTC and owners to user 99. The volume is built in memory before it is compressed, so it takes about as much memory as the app. To find every problem with the app before writing anything, call `dmg.Image.init`, then `Image.write`. There is no background image or Finder window layout yet.

Sign, notarize and staple the image with rcodesign afterwards. An ad hoc `codesign` signature leaves it valid for `hdiutil verify`.

`zig build check-dmg` makes an image of a sample app around a real executable. On Linux it tests the image with `7z` and checks the volume with `fsck.hfsplus`. On macOS it verifies and mounts the image with `hdiutil`, copies the app out with `ditto` and runs it, checks the volume with `fsck_hfs`, and signs the image ad hoc with `codesign`.

## HFS+ file names

The HFS+ volume writer stores names through its Unicode layer, which is public too. `unicode.hfsName` converts a UTF-8 file name to the UTF-16 form an HFS+ catalog stores, and `unicode.compareNames` orders two stored names as the catalog does:

```zig
const name = try macpack.unicode.hfsName(gpa, "Café.app"); // "Cafe", U+0301, ".app"
defer gpa.free(name);
const order = macpack.unicode.compareNames(name, other_name);
```

Both follow Apple's [TN1150](https://developer.apple.com/library/archive/technotes/tn/tn1150.html) and not the current Unicode standard, because HFS+ froze its tables. Names are decomposed with the Unicode 3.2 tables, apart from the characters that HFS+ leaves composed. Names are compared without regard to case, using the technote's own folding table. Where the technote is silent, names are stored as macOS stores them. The tables are generated from the data in [tools/unicode](tools/unicode/README.md).

## Development

You need Zig 0.17.1.

```sh
zig build test              # unit tests
zig build check-universal   # merge a sample universal binary
zig build check-dmg         # make and check a sample disk image
zig build check-consumer    # build examples/consumer with the build helpers
zig build check-hfs-names   # build the HFS+ name check, and run it on macOS
zig build gen-unicode       # regenerate src/unicode_tables.zig
```

On macOS, `check-universal` also verifies the sample with `lipo` and runs it. CI runs it on both Linux and macOS.

`check-consumer` runs `zig build check` in [examples/consumer](examples/consumer), a separate package that depends on macpack by path, as an app would. On macOS that build also checks its universal binary with `lipo`, extracts its zip with `ditto` and runs the extracted app, and verifies and mounts its disk image with `hdiutil` and runs the app from it. CI runs it on both Linux and macOS.

`check-hfs-names` needs macOS to do its work. It creates a scratch HFS+ disk image with `hdiutil`, makes about 115,000 files on it, and checks that macOS stores and sorts their names as `unicode.hfsName` and `unicode.compareNames` say. CI runs it on macOS.

## License

macpack is licensed under the [Apache License 2.0](LICENSE). The [NOTICE](NOTICE) file covers the Unicode data it includes.
