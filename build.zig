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
