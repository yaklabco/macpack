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

Two names in one folder that differ only in case are an error, because the volume could hold only one of them. Names are ASCII only for now. There are no resource forks, hard links or extended attributes.

`zig build check-hfsplus` writes sample volumes and has real tools judge them. On Linux it needs `fsck.hfsplus` (from hfsprogs, a build that accepts image files) and `7z`. On macOS it uses `hdiutil`, `fsck_hfs` and a read-only mount.

## Development

You need Zig 0.17.1.

```sh
zig build test              # unit tests
zig build check-universal   # merge a sample universal binary
```

On macOS, `check-universal` also verifies the sample with `lipo` and runs it. CI runs it on both Linux and macOS.

## License

macpack is licensed under the [Apache License 2.0](LICENSE).
