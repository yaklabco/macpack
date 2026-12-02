// SPDX-License-Identifier: Apache-2.0

//! Command line parsing for the macpack tool. Parsing does no I/O, so a
//! command is fully checked before anything reads or writes a file.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Name = enum { fat, zip, udif, dmg };

pub const Command = union(enum) {
    /// Show help: the overview for null, otherwise one command's help.
    help: ?Name,
    fat: Fat,
    zip: Zip,
    udif: Udif,
    dmg: Dmg,
};

pub const Fat = struct {
    output: []const u8,
    inputs: []const []const u8,
};

pub const Zip = struct {
    output: []const u8,
    /// The name entries go under. Null means the base name of `dir`.
    prefix: ?[]const u8 = null,
    dir: []const u8,
};

pub const Udif = struct {
    output: []const u8,
    volume: []const u8,
};

pub const Dmg = struct {
    output: []const u8,
    volume_name: []const u8,
    /// The app's name on the volume. Null means the base name of `app`.
    app_name: ?[]const u8 = null,
    applications_link: bool = true,
    app: []const u8,
};

pub const Problem = enum {
    missing_command,
    unknown_command,
    unknown_option,
    missing_value,
    duplicate_option,
    missing_output,
    /// A required option other than -o.
    missing_option,
    missing_input,
    unexpected_argument,
    /// A value given to an option that takes none.
    unexpected_value,
};

/// What was wrong with the command line, for the error message.
pub const Diagnostic = struct {
    /// The command being parsed, if parsing got that far.
    command: ?Name = null,
    problem: Problem = .missing_command,
    /// The argument at fault, or for `missing_input` and `missing_option`
    /// what was missing.
    arg: []const u8 = "",

    pub fn format(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (d.problem) {
            .missing_command => try w.writeAll("no command given"),
            .unknown_command => try w.print("unknown command '{s}'", .{d.arg}),
            .unknown_option => try w.print("unknown option '{s}'", .{d.arg}),
            .missing_value => try w.print("option '{s}' needs a value", .{d.arg}),
            .duplicate_option => try w.print("option '{s}' given more than once", .{d.arg}),
            .missing_output => try w.writeAll("missing -o <output>"),
            .missing_input => try w.print("missing {s}", .{d.arg}),
            .unexpected_argument => try w.print("unexpected argument '{s}'", .{d.arg}),
            .missing_option => try w.print("missing {s}", .{d.arg}),
            .unexpected_value => try w.print("option '{s}' takes no value", .{d.arg}),
        }
    }
};

pub const Error = error{Usage} || Allocator.Error;

/// Parse the arguments after the program name. Slices in the result point
/// into `args` or into memory from `arena`.
pub fn parse(arena: Allocator, args: []const []const u8, diag: *Diagnostic) Error!Command {
    diag.* = .{};
    if (args.len == 0) return usage(diag, .missing_command, "");

    const first = args[0];
    if (isHelp(first)) return .{ .help = null };
    if (std.mem.eql(u8, first, "help")) {
        if (args.len == 1) return .{ .help = null };
        const name = std.meta.stringToEnum(Name, args[1]) orelse
            return usage(diag, .unknown_command, args[1]);
        if (args.len > 2) return usage(diag, .unexpected_argument, args[2]);
        return .{ .help = name };
    }
    if (first.len > 1 and first[0] == '-') return usage(diag, .unknown_option, first);
    const name = std.meta.stringToEnum(Name, first) orelse
        return usage(diag, .unknown_command, first);
    diag.command = name;

    const rest = args[1..];
    // Help wins over any other problem, so check for it first.
    for (rest) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (isHelp(arg)) return .{ .help = name };
    }

    var output: ?[]const u8 = null;
    var prefix: ?[]const u8 = null;
    var volume_name: ?[]const u8 = null;
    var app_name: ?[]const u8 = null;
    var no_applications_link = false;
    var inputs: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var only_inputs = false;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (only_inputs or arg.len < 2 or arg[0] != '-') {
            try inputs.append(arena, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            only_inputs = true;
            continue;
        }

        // Split `--name=value`.
        const eq = if (std.mem.startsWith(u8, arg, "--")) std.mem.indexOfScalar(u8, arg, '=') else null;
        const flag = if (eq) |e| arg[0..e] else arg;
        if (name == .dmg and std.mem.eql(u8, flag, "--no-applications-link")) {
            if (eq != null) return usage(diag, .unexpected_value, flag);
            if (no_applications_link) return usage(diag, .duplicate_option, flag);
            no_applications_link = true;
            continue;
        }
        const slot: *?[]const u8 = if (std.mem.eql(u8, flag, "-o") or std.mem.eql(u8, flag, "--output"))
            &output
        else if (name == .zip and std.mem.eql(u8, flag, "--prefix"))
            &prefix
        else if (name == .dmg and std.mem.eql(u8, flag, "--volume-name"))
            &volume_name
        else if (name == .dmg and std.mem.eql(u8, flag, "--app-name"))
            &app_name
        else
            return usage(diag, .unknown_option, flag);

        const value = if (eq) |e| arg[e + 1 ..] else value: {
            i += 1;
            if (i == rest.len) return usage(diag, .missing_value, flag);
            break :value rest[i];
        };
        if (slot.* != null) return usage(diag, .duplicate_option, flag);
        // An empty prefix means the top level. Any other empty value means
        // nothing.
        if (value.len == 0 and slot != &prefix) return usage(diag, .missing_value, flag);
        slot.* = value;
    }

    const out = output orelse return usage(diag, .missing_output, "");
    if (name == .dmg and volume_name == null) return usage(diag, .missing_option, "--volume-name <name>");
    const input_name = switch (name) {
        .fat => "<thin-macho>",
        .zip => "<dir>",
        .udif => "<volume>",
        .dmg => "<app>",
    };
    if (inputs.items.len == 0) return usage(diag, .missing_input, input_name);
    if (name != .fat and inputs.items.len > 1) return usage(diag, .unexpected_argument, inputs.items[1]);

    return switch (name) {
        .fat => .{ .fat = .{ .output = out, .inputs = inputs.items } },
        .zip => .{ .zip = .{ .output = out, .prefix = prefix, .dir = inputs.items[0] } },
        .udif => .{ .udif = .{ .output = out, .volume = inputs.items[0] } },
        .dmg => .{ .dmg = .{
            .output = out,
            .volume_name = volume_name.?,
            .app_name = app_name,
            .applications_link = !no_applications_link,
            .app = inputs.items[0],
        } },
    };
}

/// The one-line usage of a command, or of the tool for null.
pub fn synopsis(name: ?Name) []const u8 {
    const n = name orelse return "usage: macpack <command> [options] <input>...\n";
    return switch (n) {
        .fat => "usage: macpack fat -o <output> <thin-macho>...\n",
        .zip => "usage: macpack zip -o <output.zip> [--prefix <name>] <dir>\n",
        .udif => "usage: macpack udif -o <output.dmg> <volume>\n",
        .dmg => "usage: macpack dmg -o <output.dmg> --volume-name <name> [--app-name <name>] [--no-applications-link] <app>\n",
    };
}

/// The full help for a command, or for the tool for null.
pub fn help(name: ?Name) []const u8 {
    const n = name orelse return comptime synopsis(null) ++
        \\
        \\Package macOS apps from any host.
        \\
        \\commands:
        \\  fat    merge thin Mach-O files into a universal binary
        \\  zip    zip a directory tree, such as an app bundle
        \\  udif   wrap a raw disk volume in a compressed disk image
        \\  dmg    make a drag-to-install disk image of an app bundle
        \\  help   show help for a command
        \\
        \\Run 'macpack <command> --help' for a command's options.
        \\
    ++ exit_status;
    return switch (n) {
        .fat => comptime synopsis(.fat) ++
            \\
            \\Merge thin 64-bit Mach-O files, one per architecture, into a
            \\universal binary, as lipo -create does.
            \\
            \\options:
            \\  -o, --output <path>  write the universal binary here
            \\  -h, --help           show this help
            \\
        ++ exit_status,
        .zip => comptime synopsis(.zip) ++
            \\
            \\Zip the tree at <dir>, as ditto -c -k --keepParent does. Symlinks
            \\stay symlinks and executables keep their execute bit. The same
            \\tree always gives the same archive.
            \\
            \\options:
            \\  -o, --output <path>  write the archive here
            \\  --prefix <name>      put the entries under <name>. The default
            \\                       is the base name of <dir>. An empty name
            \\                       puts the tree's contents at the top level.
            \\  -h, --help           show this help
            \\
        ++ exit_status,
        .udif => comptime synopsis(.udif) ++
            \\
            \\Wrap a raw disk volume, such as an HFS+ volume image, in a UDZO
            \\disk image: the compressed .dmg format that macOS mounts.
            \\
            \\options:
            \\  -o, --output <path>  write the disk image here
            \\  -h, --help           show this help
            \\
        ++ exit_status,
        .dmg => comptime synopsis(.dmg) ++
            \\
            \\Put the app bundle at <app> on an HFS+ volume next to Applications, a
            \\link to /Applications, and write the volume as a UDZO disk image. The
            \\app keeps its folders, symlinks and execute bits. The same app always
            \\gives the same image.
            \\
            \\options:
            \\  -o, --output <path>       write the disk image here
            \\  --volume-name <name>      the name the volume mounts under
            \\  --app-name <name>         the app's name on the volume. The default
            \\                            is the base name of <app>.
            \\  --no-applications-link    leave out the link to /Applications
            \\  -h, --help                show this help
            \\
        ++ exit_status,
    };
}

const exit_status =
    \\
    \\The output is written only if the command succeeds. The exit status is
    \\0 on success, 1 on failure and 2 for a usage error.
    \\
;

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

fn usage(diag: *Diagnostic, problem: Problem, arg: []const u8) error{Usage} {
    diag.problem = problem;
    diag.arg = arg;
    return error.Usage;
}

const testing = std.testing;

fn expectCommand(expected: Command, args: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    const got = parse(arena_state.allocator(), args, &diag) catch |err| {
        std.debug.print("unexpected {t}: {f}\n", .{ err, diag });
        return err;
    };
    try testing.expectEqualDeep(expected, got);
}

fn expectUsage(expected: Diagnostic, message: []const u8, args: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.Usage, parse(arena_state.allocator(), args, &diag));
    try testing.expectEqualDeep(expected, diag);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(message, try std.fmt.bufPrint(&buf, "{f}", .{diag}));
}

test "fat takes -o and one or more inputs" {
    try expectCommand(.{ .fat = .{ .output = "out", .inputs = &.{ "a", "b" } } }, &.{ "fat", "-o", "out", "a", "b" });
    try expectCommand(.{ .fat = .{ .output = "out", .inputs = &.{"a"} } }, &.{ "fat", "-o", "out", "a" });
}

test "options may follow or sit between inputs" {
    try expectCommand(.{ .fat = .{ .output = "out", .inputs = &.{ "a", "b" } } }, &.{ "fat", "a", "-o", "out", "b" });
    try expectCommand(.{ .fat = .{ .output = "out", .inputs = &.{ "a", "b" } } }, &.{ "fat", "a", "b", "--output", "out" });
}

test "long options take their value after = too" {
    try expectCommand(.{ .fat = .{ .output = "out", .inputs = &.{"a"} } }, &.{ "fat", "--output=out", "a" });
    try expectCommand(.{ .zip = .{ .output = "o.zip", .prefix = "", .dir = "d" } }, &.{ "zip", "-o", "o.zip", "--prefix=", "d" });
}

test "after --, arguments that look like options are inputs" {
    try expectCommand(.{ .fat = .{ .output = "out", .inputs = &.{ "-a", "--b" } } }, &.{ "fat", "-o", "out", "--", "-a", "--b" });
    try expectCommand(.{ .udif = .{ .output = "o.dmg", .volume = "-" } }, &.{ "udif", "-o", "o.dmg", "-" });
}

test "an option's value may start with a dash" {
    try expectCommand(.{ .zip = .{ .output = "-o.zip", .prefix = "-p", .dir = "d" } }, &.{ "zip", "-o", "-o.zip", "--prefix", "-p", "d" });
}

test "zip takes -o, an optional prefix and one directory" {
    try expectCommand(.{ .zip = .{ .output = "UTCBar.zip", .dir = "UTCBar.app" } }, &.{ "zip", "-o", "UTCBar.zip", "UTCBar.app" });
    try expectCommand(.{ .zip = .{ .output = "o.zip", .prefix = "Name.app", .dir = "dir" } }, &.{ "zip", "--prefix", "Name.app", "-o", "o.zip", "dir" });
}

test "udif takes -o and one volume" {
    try expectCommand(.{ .udif = .{ .output = "UTCBar.dmg", .volume = "volume.hfs" } }, &.{ "udif", "-o", "UTCBar.dmg", "volume.hfs" });
}

test "help forms" {
    try expectCommand(.{ .help = null }, &.{"--help"});
    try expectCommand(.{ .help = null }, &.{"-h"});
    try expectCommand(.{ .help = null }, &.{"help"});
    try expectCommand(.{ .help = .zip }, &.{ "help", "zip" });
    try expectCommand(.{ .help = .fat }, &.{ "fat", "--help" });
    try expectCommand(.{ .help = .udif }, &.{ "udif", "-h" });
}

test "help wins over other problems on the same line" {
    try expectCommand(.{ .help = .zip }, &.{ "zip", "--bogus", "-h" });
    try expectCommand(.{ .help = .fat }, &.{ "fat", "-o", "--help" });
}

test "--help after -- is an input" {
    try expectCommand(.{ .fat = .{ .output = "out", .inputs = &.{"--help"} } }, &.{ "fat", "-o", "out", "--", "--help" });
}

test "no command" {
    try expectUsage(.{ .problem = .missing_command }, "no command given", &.{});
}

test "unknown command" {
    try expectUsage(.{ .problem = .unknown_command, .arg = "pkg" }, "unknown command 'pkg'", &.{ "pkg", "-o", "x" });
    try expectUsage(.{ .problem = .unknown_command, .arg = "nope" }, "unknown command 'nope'", &.{ "help", "nope" });
    try expectUsage(.{ .problem = .unknown_option, .arg = "--verbose" }, "unknown option '--verbose'", &.{"--verbose"});
}

test "help takes at most one command" {
    try expectUsage(.{ .problem = .unexpected_argument, .arg = "udif" }, "unexpected argument 'udif'", &.{ "help", "zip", "udif" });
}

test "unknown option" {
    try expectUsage(.{ .command = .zip, .problem = .unknown_option, .arg = "--level" }, "unknown option '--level'", &.{ "zip", "-o", "o.zip", "--level", "9", "d" });
    try expectUsage(.{ .command = .fat, .problem = .unknown_option, .arg = "--prefix" }, "unknown option '--prefix'", &.{ "fat", "-o", "o", "--prefix", "p", "a" });
    try expectUsage(.{ .command = .fat, .problem = .unknown_option, .arg = "-x" }, "unknown option '-x'", &.{ "fat", "-x" });
}

test "an option at the end with no value" {
    try expectUsage(.{ .command = .fat, .problem = .missing_value, .arg = "-o" }, "option '-o' needs a value", &.{ "fat", "a", "-o" });
    try expectUsage(.{ .command = .zip, .problem = .missing_value, .arg = "--prefix" }, "option '--prefix' needs a value", &.{ "zip", "-o", "o", "d", "--prefix" });
}

test "an option given twice" {
    try expectUsage(.{ .command = .fat, .problem = .duplicate_option, .arg = "--output" }, "option '--output' given more than once", &.{ "fat", "-o", "a", "--output", "b", "c" });
    try expectUsage(.{ .command = .zip, .problem = .duplicate_option, .arg = "--prefix" }, "option '--prefix' given more than once", &.{ "zip", "-o", "a", "--prefix", "x", "--prefix=y", "d" });
}

test "missing output" {
    try expectUsage(.{ .command = .fat, .problem = .missing_output }, "missing -o <output>", &.{ "fat", "a", "b" });
    try expectUsage(.{ .command = .udif, .problem = .missing_output }, "missing -o <output>", &.{ "udif", "v" });
}

test "missing input" {
    try expectUsage(.{ .command = .fat, .problem = .missing_input, .arg = "<thin-macho>" }, "missing <thin-macho>", &.{ "fat", "-o", "out" });
    try expectUsage(.{ .command = .zip, .problem = .missing_input, .arg = "<dir>" }, "missing <dir>", &.{ "zip", "-o", "out" });
    try expectUsage(.{ .command = .udif, .problem = .missing_input, .arg = "<volume>" }, "missing <volume>", &.{ "udif", "-o", "out" });
}

test "zip and udif take one input" {
    try expectUsage(.{ .command = .zip, .problem = .unexpected_argument, .arg = "e" }, "unexpected argument 'e'", &.{ "zip", "-o", "o", "d", "e" });
    try expectUsage(.{ .command = .udif, .problem = .unexpected_argument, .arg = "w" }, "unexpected argument 'w'", &.{ "udif", "-o", "o", "v", "w" });
}

test "an empty output path is refused" {
    try expectUsage(.{ .command = .fat, .problem = .missing_value, .arg = "-o" }, "option '-o' needs a value", &.{ "fat", "-o", "", "a" });
    try expectUsage(.{ .command = .zip, .problem = .missing_value, .arg = "--output" }, "option '--output' needs a value", &.{ "zip", "--output=", "d" });
}

test "every help text starts with its synopsis and names its options" {
    try testing.expect(std.mem.startsWith(u8, help(null), synopsis(null)));
    inline for (@typeInfo(Name).@"enum".field_names) |field| {
        const name = @field(Name, field);
        try testing.expect(std.mem.startsWith(u8, help(name), synopsis(name)));
        try testing.expect(std.mem.indexOf(u8, help(name), "--output") != null);
        try testing.expect(std.mem.indexOf(u8, help(null), "  " ++ field ++ " ") != null);
    }
    try testing.expect(std.mem.indexOf(u8, help(.zip), "--prefix") != null);
}

test "dmg takes -o, a volume name and one app" {
    try expectCommand(.{ .dmg = .{ .output = "UTCBar.dmg", .volume_name = "UTCBar", .app = "zig-out/UTCBar.app" } }, &.{ "dmg", "-o", "UTCBar.dmg", "--volume-name", "UTCBar", "zig-out/UTCBar.app" });
    try expectCommand(.{ .dmg = .{ .output = "o.dmg", .volume_name = "My App", .app = "a" } }, &.{ "dmg", "a", "--volume-name=My App", "--output=o.dmg" });
}

test "dmg takes an app name and can leave out the Applications link" {
    try expectCommand(.{ .dmg = .{
        .output = "o.dmg",
        .volume_name = "V",
        .app_name = "Demo.app",
        .applications_link = false,
        .app = "bundle",
    } }, &.{ "dmg", "--no-applications-link", "-o", "o.dmg", "--app-name", "Demo.app", "--volume-name", "V", "bundle" });
}

test "dmg needs a volume name" {
    try expectUsage(.{ .command = .dmg, .problem = .missing_option, .arg = "--volume-name <name>" }, "missing --volume-name <name>", &.{ "dmg", "-o", "o.dmg", "App.app" });
    try expectUsage(.{ .command = .dmg, .problem = .missing_value, .arg = "--volume-name" }, "option '--volume-name' needs a value", &.{ "dmg", "-o", "o.dmg", "--volume-name=", "App.app" });
    try expectUsage(.{ .command = .dmg, .problem = .missing_value, .arg = "--app-name" }, "option '--app-name' needs a value", &.{ "dmg", "-o", "o.dmg", "--volume-name", "V", "--app-name", "", "App.app" });
}

test "dmg needs one app" {
    try expectUsage(.{ .command = .dmg, .problem = .missing_input, .arg = "<app>" }, "missing <app>", &.{ "dmg", "-o", "o.dmg", "--volume-name", "V" });
    try expectUsage(.{ .command = .dmg, .problem = .unexpected_argument, .arg = "B.app" }, "unexpected argument 'B.app'", &.{ "dmg", "-o", "o.dmg", "--volume-name", "V", "A.app", "B.app" });
}

test "--no-applications-link takes no value and is given once" {
    try expectUsage(.{ .command = .dmg, .problem = .unexpected_value, .arg = "--no-applications-link" }, "option '--no-applications-link' takes no value", &.{ "dmg", "-o", "o", "--volume-name", "V", "--no-applications-link=yes", "A.app" });
    try expectUsage(.{ .command = .dmg, .problem = .duplicate_option, .arg = "--no-applications-link" }, "option '--no-applications-link' given more than once", &.{ "dmg", "-o", "o", "--volume-name", "V", "--no-applications-link", "--no-applications-link", "A.app" });
}

test "dmg options belong to dmg only" {
    try expectUsage(.{ .command = .zip, .problem = .unknown_option, .arg = "--volume-name" }, "unknown option '--volume-name'", &.{ "zip", "-o", "o", "--volume-name", "V", "d" });
    try expectUsage(.{ .command = .udif, .problem = .unknown_option, .arg = "--no-applications-link" }, "unknown option '--no-applications-link'", &.{ "udif", "-o", "o", "--no-applications-link", "v" });
    try expectUsage(.{ .command = .dmg, .problem = .unknown_option, .arg = "--prefix" }, "unknown option '--prefix'", &.{ "dmg", "-o", "o", "--prefix", "p", "a" });
}

test "dmg help names its options" {
    try expectCommand(.{ .help = .dmg }, &.{ "dmg", "--help" });
    for ([_][]const u8{ "--volume-name", "--app-name", "--no-applications-link" }) |option| {
        try testing.expect(std.mem.indexOf(u8, help(.dmg), option) != null);
    }
}
