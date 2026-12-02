# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `fat.merge` and `fat.plan`: merge thin 64-bit Mach-O files into a universal binary, as `lipo -create` does. Slices are ordered by alignment and placed on 4 KiB (x86_64) or 16 KiB (arm64) boundaries.
- The `macpack` command line tool, with `fat`, `zip`, `udif` and `dmg` commands that make a universal binary, a zip of a directory tree, a UDZO disk image of a raw volume and a drag-to-install disk image of an app bundle. Each command checks its inputs first and writes its output atomically, so a failed run leaves no partial file. Usage errors exit with status 2 and other failures with status 1. `--help` describes each command.
- `zig build check-universal`, which merges a sample program built for arm64 and x86_64 and, on macOS, checks it with `lipo` and runs it.
- `zip.Writer`: a streaming, deterministic zip writer for app bundles. It stores or deflates files, keeps symlinks and Unix permissions, and adds a whole directory tree with `addTree`. `zig build check-zip` checks a sample with unzip, 7z and, on macOS, ditto.
- `udif.write`: wrap a raw disk volume in a UDZO disk image (zlib-compressed UDIF) with no partition map. Output is deterministic. `zig build check-udif` checks sample images with 7z on Linux and with `hdiutil verify` and `hdiutil attach` on macOS.
- `hfsplus.Tree` and `hfsplus.Volume`: build a raw HFS+ volume image from a directory tree of folders, files and symbolic links, with POSIX modes and owners. `zig build check-hfsplus` verifies sample volumes with `fsck.hfsplus` and `7z` on Linux, and with `fsck_hfs` and a read-only mount on macOS.
- `dmg.create`, `dmg.Image` and `dmg.volumeTree`: turn an app bundle into a drag-to-install UDZO disk image, with the app and a link to `/Applications` on an HFS+ volume. `zig build check-dmg` checks a sample image with 7z and `fsck.hfsplus` on Linux. On macOS it mounts the image, copies the app out with `ditto` and runs it, runs `fsck_hfs`, and signs the image ad hoc with `codesign`.
- `hfsplus.Tree.addFromDir`: load a directory from disk as a named folder of a tree, beside other entries.
- `unicode.hfsName` and `unicode.compareNames`: convert a file name to the decomposed UTF-16 form that HFS+ stores, and order names as the HFS+ catalog does, both as Apple's TN1150 specifies. `zig build gen-unicode` generates their tables from Unicode 3.2 data and the technote's case folding, and `zig build check-hfs-names` compares the results with a real HFS+ volume on macOS.
- Build helpers for dependents: `addUniversal`, `addZip`, `addUdif` and `addDmg` in macpack's `build.zig` run the `macpack` tool as cached build steps and return their outputs as `LazyPath`s. [examples/consumer](examples/consumer) uses them to build a universal binary, a zipped app bundle and a disk image, and `zig build check-consumer` builds it and, on macOS, verifies the results with `lipo`, `ditto` and `hdiutil`.
- `udif.validate`: check a volume and options as `udif.write` would, without writing anything.

### Fixed

- `udif.write` reported running out of memory while building its block table or property list as `error.WriteFailed`. It now returns `error.OutOfMemory`.
