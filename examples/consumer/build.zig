// SPDX-License-Identifier: Apache-2.0

//! An app's release build that uses macpack as a dependency: it builds a
//! program for both Mac architectures, merges them into a universal binary,
//! lays out Demo.app around it, zips the bundle and makes a disk image of it.
//!
//!     zig build          zig-out/bin/demo, zig-out/Demo.zip and zig-out/Demo.dmg
//!     zig build check    the same, and on macOS, verify them with Apple's tools

const std = @import("std");
const builtin = @import("builtin");
const macpack = @import("macpack");

pub fn build(b: *std.Build) void {
    // The helpers run the macpack tool on this machine, so it takes no target.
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

    const bundle_tool = b.addExecutable(.{
        .name = "bundle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bundle.zig"),
            .target = b.graph.host,
        }),
    });
    const bundle = b.addRunArtifact(bundle_tool);
    const bundle_dir = bundle.addOutputDirectoryArg("bundle");
    bundle.addFileArg(universal);
    bundle.addFileArg(b.path("Info.plist"));
    const app = bundle_dir.path(b, "Demo.app");

    const zip = macpack.addZip(b, dep, .{ .dir = app, .prefix = "Demo.app", .name = "Demo.zip" });
    const dmg = macpack.addDmg(b, dep, .{ .app = app, .app_name = "Demo.app", .volume_name = "Demo", .name = "Demo.dmg" });

    b.getInstallStep().dependOn(&b.addInstallBinFile(universal, "demo").step);
    b.getInstallStep().dependOn(&b.addInstallFile(zip, "Demo.zip").step);
    b.getInstallStep().dependOn(&b.addInstallFile(dmg, "Demo.dmg").step);

    const check = b.step("check", "Build the universal binary, zip and disk image; on macOS, verify them with lipo, ditto and hdiutil");
    check.dependOn(b.getInstallStep());

    // Built on every host, so that it compiles everywhere. It runs on macOS.
    const check_dmg_tool = b.addExecutable(.{
        .name = "check_dmg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_dmg.zig"),
            .target = b.graph.host,
        }),
    });
    check.dependOn(&check_dmg_tool.step);
    if (builtin.os.tag == .macos) addMacChecks(b, check, universal, zip, dmg, check_dmg_tool);
}

/// Check the outputs with Apple's own tools: lipo reads the universal
/// binary, ditto extracts the zip and the extracted app runs, and hdiutil
/// verifies and mounts the disk image and the app runs from it.
fn addMacChecks(
    b: *std.Build,
    check: *std.Build.Step,
    universal: std.Build.LazyPath,
    zip: std.Build.LazyPath,
    dmg: std.Build.LazyPath,
    check_dmg_tool: *std.Build.Step.Compile,
) void {
    const info = b.addSystemCommand(&.{ "lipo", "-info" });
    info.addFileArg(universal);
    info.expectStdOutMatch("x86_64 arm64");
    check.dependOn(&info.step);

    // lipo takes the input file before the command.
    const verify = b.addSystemCommand(&.{"lipo"});
    verify.addFileArg(universal);
    verify.addArgs(&.{ "-verify_arch", "x86_64", "arm64" });
    check.dependOn(&verify.step);

    const ditto = b.addSystemCommand(&.{ "ditto", "-x", "-k" });
    ditto.addFileArg(zip);
    const extracted = ditto.addOutputDirectoryArg("extracted");

    // Run the app's executable, then run it again through the bundle's
    // symlink, which only works if ditto restored it as a symlink.
    for ([_][]const u8{ "MacOS/demo", "Resources/bin/demo" }) |path| {
        const run = std.Build.Step.Run.create(b, b.fmt("run Demo.app/Contents/{s}", .{path}));
        run.addFileArg(extracted.path(b, b.fmt("Demo.app/Contents/{s}", .{path})));
        run.expectStdErrMatch("hello from ");
        check.dependOn(&run.step);
    }

    // hdiutil attaches the image, so the check runs every time.
    const check_dmg = b.addRunArtifact(check_dmg_tool);
    check_dmg.has_side_effects = true;
    _ = check_dmg.addOutputDirectoryArg("check-dmg");
    check_dmg.addFileArg(dmg);
    check.dependOn(&check_dmg.step);
}
