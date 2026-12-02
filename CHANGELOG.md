# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `fat.merge` and `fat.plan`: merge thin 64-bit Mach-O files into a universal binary, as `lipo -create` does. Slices are ordered by alignment and placed on 4 KiB (x86_64) or 16 KiB (arm64) boundaries.
- `macpack fat -o <output> <thin>...` command.
- `hfsplus.Tree` and `hfsplus.Volume`: build a raw HFS+ volume image from a directory tree of folders, files and symbolic links, with POSIX modes and owners. `zig build check-hfsplus` verifies sample volumes with `fsck.hfsplus` and `7z` on Linux, and with `fsck_hfs` and a read-only mount on macOS.
- `zig build check-universal`, which merges a sample program built for arm64 and x86_64 and, on macOS, checks it with `lipo` and runs it.
