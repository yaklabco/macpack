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
    addGenUnicode(b, test_step);
    addCheckHfsNames(b, mod);
}

/// `zig build check-hfs-names`: build the program that compares the Unicode
/// handling of HFS+ names with macOS. On macOS, also run it, against a
/// scratch HFS+ disk image that it creates with hdiutil.
fn addCheckHfsNames(b: *std.Build, macpack: *std.Build.Module) void {
    const step = b.step("check-hfs-names", "On macOS, compare HFS+ name storage and ordering with a real HFS+ volume");

    const check = b.addExecutable(.{
        .name = "check-hfs-names",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/check_hfs_names.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "macpack", .module = macpack }},
        }),
    });
    step.dependOn(&b.addInstallArtifact(check, .{ .dest_dir = .{ .override = .{ .custom = "check" } } }).step);

    if (builtin.os.tag != .macos) return;

    const run = b.addRunArtifact(check);
    _ = run.addOutputDirectoryArg("hfs-names");
    // The result depends on the macOS it runs on, so it is never cached.
    run.has_side_effects = true;
    step.dependOn(&run.step);
}

/// `zig build gen-unicode`: regenerate src/unicode_tables.zig from the inputs
/// in tools/unicode. With `-Dunicode-data` or `-Dfast-unicode-compare`, first
/// rebuild that input from the file its publisher distributes.
///
/// The generator's own tests join `zig build test`. One of them fails when
/// the checked-in tables are not what the generator produces.
fn addGenUnicode(b: *std.Build, test_step: *std.Build.Step) void {
    const unicode_data_path = "tools/unicode/UnicodeData-3.2.0.trimmed.txt";
    const case_folding_path = "tools/unicode/hfsplus-casefold.txt";
    const tables_path = "src/unicode_tables.zig";

    const mod = b.createModule(.{
        .root_source_file = b.path("tools/gen_unicode.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    // The drift test embeds the checked-in tables, which live outside tools/.
    mod.addAnonymousImport("checked_in_tables", .{ .root_source_file = b.path(tables_path) });
    const tool = b.addExecutable(.{ .name = "gen-unicode", .root_module = mod });

    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);

    const step = b.step("gen-unicode", "Regenerate src/unicode_tables.zig from the inputs in tools/unicode");
    const update = b.addUpdateSourceFiles();
    step.dependOn(&update.step);

    var unicode_data = b.path(unicode_data_path);
    if (b.option([]const u8, "unicode-data", "gen-unicode: rebuild the trimmed Unicode data from this UnicodeData-3.2.0.txt")) |path| {
        const trim = b.addRunArtifact(tool);
        trim.addArg("trim-unicode-data");
        trim.addFileArg(.{ .cwd_relative = path });
        unicode_data = trim.addOutputFileArg("UnicodeData.trimmed.txt");
        update.addCopyFileToSource(unicode_data, unicode_data_path);
    }

    var case_folding = b.path(case_folding_path);
    if (b.option([]const u8, "fast-unicode-compare", "gen-unicode: rebuild the case folding from this FastUnicodeCompare.c (TN1150)")) |path| {
        const import = b.addRunArtifact(tool);
        import.addArg("import-case-folding");
        import.addFileArg(.{ .cwd_relative = path });
        case_folding = import.addOutputFileArg("hfsplus-casefold.txt");
        update.addCopyFileToSource(case_folding, case_folding_path);
    }

    const generate = b.addRunArtifact(tool);
    generate.addArg("tables");
    generate.addFileArg(unicode_data);
    generate.addFileArg(case_folding);
    update.addCopyFileToSource(generate.addOutputFileArg("unicode_tables.zig"), tables_path);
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
