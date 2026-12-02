# macpack

Package macOS apps from any host, in pure Zig.

macpack turns a built `.app` into the artefacts you ship: a universal binary, a zip, and a compressed drag-to-install disk image. It needs no Apple tools, no shell scripts and no Mac, so `zig build` can produce a release from Linux. Code signing and notarization are left to [rcodesign](https://github.com/indygreg/apple-platform-rs).

macpack is in early development. Universal binaries work today. Zip and disk image support are next.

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

`hfsplus.Tree.fromDir` loads a directory from disk instead, sorted by name and without following symbolic links. The volume is plain HFS+: case-insensitive, no journal, 4 KiB blocks by default, and exactly as large as its contents unless you ask for free space. The same tree always gives the same bytes. Every date defaults to 2001-01-01 UTC and every owner to user 99, which macOS shows as whoever is looking.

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

## HFS+ file names

The HFS+ volume writer is not here yet, but its Unicode layer is. `unicode.hfsName` converts a UTF-8 file name to the UTF-16 form an HFS+ catalog stores, and `unicode.compareNames` orders two stored names as the catalog does:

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
zig build check-hfs-names   # build the HFS+ name check, and run it on macOS
zig build gen-unicode       # regenerate src/unicode_tables.zig
```

On macOS, `check-universal` also verifies the sample with `lipo` and runs it. CI runs it on both Linux and macOS.

`check-hfs-names` needs macOS to do its work. It creates a scratch HFS+ disk image with `hdiutil`, makes about 115,000 files on it, and checks that macOS stores and sorts their names as `unicode.hfsName` and `unicode.compareNames` say. CI runs it on macOS.

## License

macpack is licensed under the [Apache License 2.0](LICENSE). The [NOTICE](NOTICE) file covers the Unicode data it includes.
