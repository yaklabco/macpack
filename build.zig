// SPDX-License-Identifier: Apache-2.0

const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("macpack", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "macpack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "macpack", .module = mod }},
        }),
    });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    addCheckUniversal(b, exe);
    addCheckZip(b);
    addCheckUdif(b);
    addCheckHfsplus(b);
}

/// `zig build check-zip`: zip a sample app bundle with nested directories,
/// an executable, framework symlinks and non-ASCII names. Test it with
/// unzip, extract it and check the result. Then do the same with 7z, or on
/// macOS with ditto, and list it with zipinfo. A missing tool fails the step.
fn addCheckZip(b: *std.Build) void {
    const step = b.step("check-zip", "Zip a sample app; check it with unzip, plus 7z (Linux) or ditto and zipinfo (macOS)");

    // The sample runs on the build host, whatever -Dtarget says.
    const host_macpack = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.graph.host,
    });
    const sample = b.addExecutable(.{
        .name = "zip-sample",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/zip_sample.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "macpack", .module = host_macpack }},
        }),
    });

    const make = b.addRunArtifact(sample);
    make.addArg("make");
    _ = make.addOutputDirectoryArg("tree");
    const zip = make.addOutputFileArg("Sample.zip");
    step.dependOn(&b.addInstallFile(zip, "check/Sample.zip").step);

    const unzip = b.findProgramLazy(.{ .names = &.{"unzip"} });
    const unzip_test = std.Build.Step.Run.create(b, "unzip -t Sample.zip");
    unzip_test.addFileArg(unzip);
    unzip_test.addArg("-t");
    unzip_test.addFileArg(zip);
    step.dependOn(&unzip_test.step);

    const unzip_extract = std.Build.Step.Run.create(b, "unzip Sample.zip");
    unzip_extract.addFileArg(unzip);
    unzip_extract.addArg("-q");
    unzip_extract.addFileArg(zip);
    unzip_extract.addArg("-d");
    const unzip_out = unzip_extract.addOutputDirectoryArg("unzip");
    step.dependOn(&verifyExtracted(b, sample, unzip_out, "unzip").step);

    if (builtin.os.tag == .macos) {
        const zipinfo = std.Build.Step.Run.create(b, "zipinfo Sample.zip");
        zipinfo.addFileArg(b.findProgramLazy(.{ .names = &.{"zipinfo"} }));
        zipinfo.addFileArg(zip);
        step.dependOn(&zipinfo.step);

        const ditto = std.Build.Step.Run.create(b, "ditto -x -k Sample.zip");
        ditto.addFileArg(b.findProgramLazy(.{ .names = &.{"ditto"} }));
        ditto.addArgs(&.{ "-x", "-k" });
        ditto.addFileArg(zip);
        const ditto_out = ditto.addOutputDirectoryArg("ditto");
        step.dependOn(&verifyExtracted(b, sample, ditto_out, "ditto").step);
    } else {
        // p7zip installs 7z; 7-Zip's own Linux build installs 7zz.
        const seven = b.findProgramLazy(.{ .names = &.{ "7z", "7zz" } });
        const seven_test = std.Build.Step.Run.create(b, "7z t Sample.zip");
        seven_test.addFileArg(seven);
        seven_test.addArg("t");
        seven_test.addFileArg(zip);
        step.dependOn(&seven_test.step);

        const seven_extract = std.Build.Step.Run.create(b, "7z x Sample.zip");
        seven_extract.addFileArg(seven);
        seven_extract.addArgs(&.{ "x", "-y" });
        const seven_out = seven_extract.addPrefixedOutputDirectoryArg("-o", "7z");
        seven_extract.addFileArg(zip);
        step.dependOn(&verifyExtracted(b, sample, seven_out, "7z").step);
    }
}

/// Check that an extractor rebuilt the sample bundle in `dir`.
fn verifyExtracted(b: *std.Build, sample: *std.Build.Step.Compile, dir: std.Build.LazyPath, tool: []const u8) *std.Build.Step.Run {
    const verify = b.addRunArtifact(sample);
    verify.setName(b.fmt("verify {s} extraction", .{tool}));
    verify.addArg("verify");
    verify.addDirectoryArg(dir);
    return verify;
}

/// `zig build check-universal`: merge a sample program built for arm64 and
/// x86_64. On macOS, also check the result with lipo and run it.
fn addCheckUniversal(b: *std.Build, macpack: *std.Build.Step.Compile) void {
    const step = b.step("check-universal", "Merge a sample universal binary; on macOS, verify it with lipo and run it");

    const merge = b.addRunArtifact(macpack);
    merge.addArgs(&.{ "fat", "-o" });
    const universal = merge.addOutputFileArg("hello");
    for ([_]std.Target.Cpu.Arch{ .aarch64, .x86_64 }) |arch| {
        const hello = b.addExecutable(.{
            .name = b.fmt("hello-{t}", .{arch}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/hello.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .macos }),
                .optimize = .ReleaseSmall,
            }),
        });
        merge.addArtifactArg(hello);
    }
    step.dependOn(&b.addInstallFile(universal, "check/hello-universal").step);

    if (builtin.os.tag != .macos) return;

    // lipo takes the input file before the command.
    const verify = b.addSystemCommand(&.{"lipo"});
    verify.addFileArg(universal);
    verify.addArgs(&.{ "-verify_arch", "x86_64", "arm64" });
    step.dependOn(&verify.step);

    const info = b.addSystemCommand(&.{ "lipo", "-info" });
    info.addFileArg(universal);
    step.dependOn(&info.step);

    // Runs the slice for the CI machine's own architecture.
    const run = std.Build.Step.Run.create(b, "run universal binary");
    run.addFileArg(universal);
    run.expectStdErrMatch("hello from ");
    step.dependOn(&run.step);
}

/// `zig build check-udif`: wrap sample volumes in UDZO images and check them
/// with independent tools: 7-Zip on Linux, hdiutil on macOS.
fn addCheckUdif(b: *std.Build) void {
    const step = b.step("check-udif", "Wrap sample volumes in UDZO images; check them with 7z (Linux) or hdiutil (macOS)");

    // The tool runs on the build host, whatever -Dtarget says.
    const host_macpack = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const tool = b.addExecutable(.{
        .name = "check-udif",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/check_udif.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "macpack", .module = host_macpack }},
        }),
    });
    const run = b.addRunArtifact(tool);
    // It checks external tools, so it runs every time.
    run.has_side_effects = true;
    _ = run.addOutputDirectoryArg("check-udif");
    step.dependOn(&run.step);
}

/// `zig build check-hfsplus`: write sample HFS+ volume images and have real
/// tools judge them. On Linux that is `fsck.hfsplus` and `7z`, which must be
/// installed. On macOS it is `hdiutil`, `fsck_hfs` and a read-only mount.
fn addCheckHfsplus(b: *std.Build) void {
    const step = b.step("check-hfsplus", "Write sample HFS+ volumes; check them with fsck.hfsplus and 7z (Linux) or fsck_hfs and a mount (macOS)");

    // The tool runs on the build host, whatever -Dtarget says.
    const host_macpack = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const tool = b.addExecutable(.{
        .name = "check-hfsplus",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/check_hfsplus.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "macpack", .module = host_macpack }},
        }),
    });
    const run = b.addRunArtifact(tool);
    // It checks external tools, so it runs every time.
    run.has_side_effects = true;
    const out = run.addOutputDirectoryArg("check-hfsplus");

    for ([_][]const u8{ "sample.hfs", "sample-512.hfs", "large.hfs", "random.hfs" }) |image| {
        step.dependOn(&b.addInstallFile(out.path(b, image), b.fmt("check/{s}", .{image})).step);
    }
}
