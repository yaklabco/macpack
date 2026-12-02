// SPDX-License-Identifier: Apache-2.0

const std = @import("std");
const builtin = @import("builtin");

// Build helpers for packages that depend on macpack: addUniversal, addZip,
// addUdif and addDmg. Each one adds a step that runs the `macpack` tool and
// returns its output as a cached LazyPath:
//
//     const macpack = @import("macpack");
//     const dep = b.dependency("macpack", .{ .optimize = .ReleaseSafe });
//     const universal = macpack.addUniversal(b, dep, .{
//         .inputs = &.{ arm64_exe.getEmittedBin(), x86_64_exe.getEmittedBin() },
//         .name = "UTCBar",
//     });
//
// Pass no `target` to `b.dependency`. The helpers run the tool on the build
// host, so it must be built for the host, which is the default.

pub const UniversalOptions = struct {
    /// Thin 64-bit Mach-O files, one per architecture, such as the emitted
    /// binaries of one executable built for aarch64-macos and x86_64-macos.
    inputs: []const std.Build.LazyPath,
    /// The output's file name.
    name: []const u8,
};

/// Merge thin Mach-O files into a universal binary, as `lipo -create` does.
pub fn addUniversal(b: *std.Build, dep: *std.Build.Dependency, options: UniversalOptions) std.Build.LazyPath {
    const run = runTool(b, dep, b.fmt("macpack fat {s}", .{options.name}));
    run.addArgs(&.{ "fat", "-o" });
    const output = run.addOutputFileArg(options.name);
    run.addArg("--");
    for (options.inputs) |input| run.addFileArg(input);
    return output;
}

pub const ZipOptions = struct {
    /// The directory to zip, such as an app bundle.
    dir: std.Build.LazyPath,
    /// The name every entry goes under, such as "UTCBar.app". An empty
    /// prefix puts the directory's contents at the top level. There is no
    /// default, because a generated directory's own name is a cache hash.
    prefix: []const u8,
    /// The output's file name, such as "UTCBar.zip".
    name: []const u8,
};

/// Zip a directory tree, keeping symlinks and execute bits, as
/// `ditto -c -k --keepParent` does.
///
/// A generated directory, such as a WriteFiles or Run step output, is
/// cached: its path changes whenever its contents do. For any other
/// directory, such as one in the source tree, the build cannot see a change
/// inside it, so the zip step runs on every build.
pub fn addZip(b: *std.Build, dep: *std.Build.Dependency, options: ZipOptions) std.Build.LazyPath {
    const run = runTool(b, dep, b.fmt("macpack zip {s}", .{options.name}));
    run.addArgs(&.{ "zip", "-o" });
    const output = run.addOutputFileArg(options.name);
    run.addArgs(&.{ "--prefix", options.prefix, "--" });
    run.addDirectoryArg(options.dir);
    switch (options.dir) {
        .generated => {},
        else => run.has_side_effects = true,
    }
    return output;
}

pub const UdifOptions = struct {
    /// A raw disk volume, such as an HFS+ volume image.
    volume: std.Build.LazyPath,
    /// The output's file name, such as "UTCBar.dmg".
    name: []const u8,
};

/// Wrap a raw disk volume in a compressed UDZO disk image.
pub fn addUdif(b: *std.Build, dep: *std.Build.Dependency, options: UdifOptions) std.Build.LazyPath {
    const run = runTool(b, dep, b.fmt("macpack udif {s}", .{options.name}));
    run.addArgs(&.{ "udif", "-o" });
    const output = run.addOutputFileArg(options.name);
    run.addArg("--");
    run.addFileArg(options.volume);
    return output;
}

pub const DmgOptions = struct {
    /// The app bundle to put on the volume.
    app: std.Build.LazyPath,
    /// The app's name on the volume, such as "UTCBar.app". There is no
    /// default, because a generated directory's own name is a cache hash.
    app_name: []const u8,
    /// The name the volume mounts under, such as "UTCBar".
    volume_name: []const u8,
    /// Put a link to /Applications next to the app.
    applications_link: bool = true,
    /// The output's file name, such as "UTCBar.dmg".
    name: []const u8,
};

/// Make a drag-to-install disk image: the app bundle on an HFS+ volume
/// next to a link to /Applications, in a UDZO image.
///
/// The app directory is cached as `addZip` caches its directory: a
/// generated one is tracked by its path, and any other one is read again
/// on every build.
pub fn addDmg(b: *std.Build, dep: *std.Build.Dependency, options: DmgOptions) std.Build.LazyPath {
    const run = runTool(b, dep, b.fmt("macpack dmg {s}", .{options.name}));
    run.addArgs(&.{ "dmg", "-o" });
    const output = run.addOutputFileArg(options.name);
    run.addArgs(&.{ "--volume-name", options.volume_name, "--app-name", options.app_name });
    if (!options.applications_link) run.addArg("--no-applications-link");
    run.addArg("--");
    run.addDirectoryArg(options.app);
    switch (options.app) {
        .generated => {},
        else => run.has_side_effects = true,
    }
    return output;
}

/// A step that runs the `macpack` tool from `dep`, which must be built for
/// the build host.
fn runTool(b: *std.Build, dep: *std.Build.Dependency, name: []const u8) *std.Build.Step.Run {
    const tool = dep.artifact("macpack");
    const target = tool.rootModuleTarget();
    const host = b.graph.host.result;
    if (target.cpu.arch != host.cpu.arch or target.os.tag != host.os.tag) {
        std.debug.panic("the macpack dependency is built for {t}-{t}, but its helpers run it on this {t}-{t} host; " ++
            "pass no target to b.dependency(\"macpack\", ...)", .{ target.cpu.arch, target.os.tag, host.cpu.arch, host.os.tag });
    }
    const run = b.addRunArtifact(tool);
    run.setName(name);
    return run;
}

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
    // The command line tool's own tests, such as argument parsing.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module })).step);

    addCheckUniversal(b, exe);
    addCheckConsumer(b);
    addCheckZip(b);
    addCheckUdif(b);
    addCheckHfsplus(b);
    addCheckDmg(b);
    addGenUnicode(b, test_step);
    addCheckHfsNames(b, mod);
}

/// `zig build check-consumer`: build examples/consumer, a separate package
/// that uses the build helpers as a dependent would, and run its own
/// `check` step. On macOS that verifies the outputs with Apple's tools.
fn addCheckConsumer(b: *std.Build) void {
    const step = b.step("check-consumer", "Build the example that uses the build helpers; on macOS, verify its output with lipo and ditto");
    const run = std.Build.Step.Run.create(b, "zig build check (examples/consumer)");
    run.addFileArg(.zig_exe);
    run.addArgs(&.{ "build", "check", "--summary", "all" });
    run.setCwd(b.path("examples/consumer"));
    // The nested build has its own cache, and this step cannot see its inputs.
    run.has_side_effects = true;
    step.dependOn(&run.step);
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

/// `zig build check-dmg`: build a sample app around a program for the host,
/// make a disk image of it with `dmg.create`, and have real tools judge the
/// image. On Linux that is `7z` and `fsck.hfsplus`, which must be installed.
/// On macOS it is `hdiutil`, `diskutil`, `ditto`, `fsck_hfs` and `codesign`.
fn addCheckDmg(b: *std.Build) void {
    const step = b.step("check-dmg", "Make a disk image of a sample app; check it with 7z and fsck.hfsplus (Linux) or hdiutil, ditto, fsck_hfs and codesign (macOS)");

    // Everything here runs on the build host, whatever -Dtarget says.
    const host_macpack = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const tool = b.addExecutable(.{
        .name = "check-dmg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/check_dmg.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "macpack", .module = host_macpack }},
        }),
    });
    // The app's executable, which the macOS check copies out and runs.
    const sample = b.addExecutable(.{
        .name = "Sample",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/hello.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSmall,
        }),
    });

    const run = b.addRunArtifact(tool);
    // It checks external tools, so it runs every time.
    run.has_side_effects = true;
    const out = run.addOutputDirectoryArg("check-dmg");
    run.addArtifactArg(sample);
    step.dependOn(&b.addInstallFile(out.path(b, "Sample.dmg"), "check/Sample.dmg").step);
}
