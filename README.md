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

## Development

You need Zig 0.17.1.

```sh
zig build test              # unit tests
zig build check-universal   # merge a sample universal binary
```

On macOS, `check-universal` also verifies the sample with `lipo` and runs it. CI runs it on both Linux and macOS.

## License

macpack is licensed under the [Apache License 2.0](LICENSE).
