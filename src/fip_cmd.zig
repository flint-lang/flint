const std = @import("std");
const builtin = @import("builtin");
const clap = @import("clap");

const net = @import("net.zig");

const Registry = @import("Registry.zig");
const State = @import("State.zig");

const Commands = enum {
    help,
    list,
    install,
    update,
    remove,
    @"switch",
};
const parsers = .{
    .command = clap.parsers.enumeration(Commands),
    .language = clap.parsers.string,
    .version = clap.parsers.string,
    .@"fip-version" = clap.parsers.string,
};
const params = clap.parseParamsComptime(
    \\-h, --help    Display this help and exit
    \\<command>     The command to execute
);
const language_params = clap.parseParamsComptime(
    \\<language>
);
const version_params = clap.parseParamsComptime(
    \\<version>
);
const fip_version_params = clap.parseParamsComptime(
    \\<fip-version>
);

pub fn main(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    iter_start: std.process.Args.Iterator,
) !u8 {
    var iter: std.process.Args.Iterator = iter_start;

    var stdin_buffer: [16]u8 = @splat(0);
    var stdin_reader = std.Io.File.stdin().reader(io, &stdin_buffer);
    const stdin = &stdin_reader.interface;
    var stdout_writer = std.Io.File.stdout().writer(io, &.{});
    const stdout = &stdout_writer.interface;
    var stderr_writer = std.Io.File.stderr().writer(io, &.{});
    const stderr = &stderr_writer.interface;

    var diag = clap.Diagnostic{};
    var res = try clap.parseEx(clap.Help, &params, parsers, &iter, .{
        .diagnostic = &diag,
        .allocator = gpa,
        .terminating_positional = 0,
    });
    defer res.deinit();
    if (res.args.help != 0) {
        try printHelp(stdout);
        return 0;
    }

    const command = res.positionals[0] orelse {
        std.log.err("Missing required argument <command>", .{});
        try printHelp(stderr);
        return 1;
    };
    if (command == .update) {
        // Force-download of the registry to get the newest versions
        try Registry.delete(io, gpa, toolchain_path);
    }
    const language: ?[]const u8 = switch (command) {
        .help => null,
        .update => blk: {
            var iter_cpy = iter;
            var language_res = try clap.parseEx(clap.Help, &language_params, parsers, &iter_cpy, .{
                .diagnostic = &diag,
                .allocator = gpa,
                .terminating_positional = 0,
            });
            defer language_res.deinit();
            break :blk if (language_res.positionals[0]) |lang| b2: {
                // Check if this argument is a langauge parameter, if its not a known language then it will be
                // interpreted as a FIP version
                for ((try Registry.get(io, gpa, arena, toolchain_path)).fip) |fip| {
                    for (fip.modules) |module| {
                        if (std.mem.eql(u8, module.language, lang)) {
                            iter = iter_cpy;
                            break :b2 lang;
                        }
                    }
                } else break :b2 null;
            } else null;
        },
        else => blk: {
            var language_res = try clap.parseEx(clap.Help, &language_params, parsers, &iter, .{
                .diagnostic = &diag,
                .allocator = gpa,
                .terminating_positional = 0,
            });
            defer language_res.deinit();
            break :blk language_res.positionals[0] orelse
                if (command == .list)
                    // The 'list' command allows for the <langauge> field to be left out
                    null
                else {
                    std.log.err("Missing required argument <language> for subcommand '{s}'", .{@tagName(command)});
                    try printHelp(stderr);
                    return 1;
                };
        },
    };
    const version: ?[]const u8 = switch (command) {
        .help, .list => null,
        .update => blk: {
            var version_res = try clap.parseEx(clap.Help, &fip_version_params, parsers, &iter, .{
                .diagnostic = &diag,
                .allocator = gpa,
                .terminating_positional = 0,
            });
            defer version_res.deinit();
            break :blk if (version_res.positionals[0]) |ver| b2: {
                for ((try Registry.get(io, gpa, arena, toolchain_path)).fip) |fip| {
                    if (std.mem.eql(u8, fip.version, ver)) {
                        break :b2 ver;
                    }
                } else {
                    // Unrecognized option
                    std.log.err("Unrecognized option: {s}", .{ver});
                    return 1;
                }
            } else null;
        },
        else => blk: {
            var version_res = try clap.parseEx(clap.Help, &version_params, parsers, &iter, .{
                .diagnostic = &diag,
                .allocator = gpa,
                .terminating_positional = 0,
            });
            defer version_res.deinit();
            break :blk version_res.positionals[0] orelse
                if (command != .@"switch")
                    // The 'switch' command is the only one which has a hard requirement for the '<version>' argument to be present
                    null
                else {
                    std.log.err("Missing required argument <version> for subcommand '{s}'", .{@tagName(command)});
                    try printHelp(stderr);
                    return 1;
                };
        },
    };
    return switch (command) {
        .help => blk: {
            try printHelp(stdout);
            break :blk 0;
        },
        .list => list(io, gpa, arena, toolchain_path, stdout, language),
        .install => install(io, gpa, arena, toolchain_path, stdin, stdout, language, version),
        .update => update(io, gpa, arena, toolchain_path, stdin, stdout, language, version),
        .remove => remove(io, gpa, arena, toolchain_path, stdout, language, version),
        .@"switch" => State.setActiveFip(io, gpa, arena, toolchain_path, language.?, version.?),
    };
}

fn printHelp(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Usage: flint fip <command>
        \\
    );
    try clap.help(writer, clap.Help, &params, .{
        .indent = 2,
        .spacing_between_parameters = 0,
        .description_indent = 4,
        .description_on_new_line = false,
        .max_width = 100,
    });
    try writer.writeAll(
        \\
        \\Available commands are:
        \\  help                Print this help message
        \\
        \\  list                List all available and installed versions of the 'fip-<language>' Interop Module
        \\    [<language>]        If omitted: Lists all available and installed interop modules from all languages
        \\
        \\  install             Install a specific <version> of the 'fip-<language>' IM
        \\    <language>
        \\    [<version>]         If omitted: Installs the IM used by the currently active Flint version
        \\
        \\  update              Check for updates of the 'fip-<language>' IM
        \\    [<language>]        If omitted: Checks the IMs of all installed languages
        \\    [<fip-version>]     If omitted: Checks the <fip-version> used by the currently active Flint version
        \\
        \\  remove              Remove a specific version of the 'fip-<language>' IM
        \\    <language>
        \\    [<version>]         If omitted: Removes the IM used by the currently active Flint version
        \\
        \\  switch              Use specific version of the 'fip-<language>' IM
        \\    <language>
        \\    <version>
        \\
        \\Additional argument information:
        \\  <language>      The language identifier of an Interop Module. For example, use 'c' for 'fip-c',
        \\                  not 'fip-c' itself.
        \\  <version>       The exact version of an Interop Module, for example 'v0.4.1-r0'
        \\  <fip-version>   The FIP compatibility version, for example `v0.4.1`
        \\
        \\
    );
    try writer.flush();
}

fn list(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    stdout: *std.Io.Writer,
    language: ?[]const u8,
) !u8 {
    const fip_list = (try Registry.get(io, gpa, arena, toolchain_path)).fip;
    var languages: std.ArrayList([]const u8) = .empty;
    defer languages.deinit(gpa);
    if (language) |lang| {
        try languages.append(gpa, lang);
    } else {
        for (fip_list) |fip| {
            for (fip.modules) |module| {
                for (languages.items) |lang| {
                    if (std.mem.eql(u8, lang, module.language)) {
                        break;
                    }
                } else {
                    try languages.append(gpa, module.language);
                }
            }
        }
    }

    if (language) |lang| {
        try stdout.print(
            \\Available Interop Modules for the '{s}' language:
            \\
        , .{lang});
    } else {
        try stdout.writeAll(
            \\Available Interop Modules:
            \\
            \\
        );
    }

    const fip_installed_list = (try State.get(io, gpa, arena, toolchain_path)).fip_installed;
    const fip_active_list = (try State.get(io, gpa, arena, toolchain_path)).fip_active;
    for (languages.items) |lang| {
        if (language == null) {
            try stdout.print("fip-{s}\n", .{lang});
        }

        for (fip_list, 1..) |fip, next_fip| {
            for (fip.modules) |module| {
                if (!std.mem.eql(u8, module.language, lang)) {
                    continue;
                }
                for (module.releases, 1..) |release, next_release| {
                    if (next_fip >= fip_list.len and next_release >= module.releases.len) {
                        try stdout.print(" └─ {s}", .{release.version});
                    } else {
                        try stdout.print(" ├─ {s}", .{release.version});
                    }

                    for (fip_installed_list) |installed| {
                        if (!std.mem.eql(u8, installed.language, lang)) {
                            continue;
                        }
                        for (installed.versions) |installed_version| {
                            if (!std.mem.eql(u8, installed_version, release.version)) {
                                continue;
                            }
                            try stdout.writeAll(" [installed]");
                        }
                    }
                    for (fip_active_list) |active| {
                        if (!std.mem.eql(u8, active.language, lang)) {
                            continue;
                        }
                        if (!std.mem.eql(u8, active.version, release.version)) {
                            continue;
                        }
                        try stdout.writeAll(" [active]");
                    }
                    try stdout.writeByte('\n');
                }
            }
        }
    }
    try stdout.flush();
    return 0;
}

fn install(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    stdin: *std.Io.Reader,
    stdout: *std.Io.Writer,
    language: ?[]const u8,
    version: ?[]const u8,
) !u8 {
    const fip_list = (try Registry.get(io, gpa, arena, toolchain_path)).fip;
    var release: ?Registry.Fip.Module.Release = null;

    const target_fip_version: ?[]const u8 =
        if (version != null)
            null
        else if ((try State.get(io, gpa, arena, toolchain_path)).toolchain_active) |active| blk: {
            for ((try Registry.get(io, gpa, arena, toolchain_path)).toolchain) |toolchain| {
                if (!std.mem.eql(u8, active, toolchain.version)) {
                    continue;
                }
                break :blk toolchain.fip_version;
            } else unreachable;
        } else {
            std.log.err(
                \\Cannot call 'flint fip install {s}' with no Flint toolchain installed
                \\         Please install a Flint toolchain using 'flint install' first or manually pass the IM <version>
                \\         to install
            , .{language.?});
            return 1;
        };

    loop: for (fip_list) |fip| {
        if (target_fip_version) |target| {
            if (!std.mem.eql(u8, fip.version, target)) {
                continue;
            }
        } else if (version) |ver| {
            if (!isReleaseForFipVersion(ver, fip.version)) {
                continue;
            }
        }
        for (fip.modules) |module| {
            if (!std.mem.eql(u8, module.language, language.?)) {
                continue;
            }
            if (version) |ver| {
                for (module.releases) |rel| {
                    if (!std.mem.eql(u8, rel.version, ver)) {
                        continue;
                    }
                    release = rel;
                    break :loop;
                } else {
                    std.log.err("Requested version '{s}' for language '{s}' not found", .{ ver, language.? });
                    return 1;
                }
            } else if (module.releases.len > 0) {
                release = module.releases[0];
                break :loop;
            }
        }
    }
    std.debug.assert(release != null);

    const fip_path = try gpa.print("{s}{c}fip", .{ toolchain_path, std.fs.path.sep });
    defer gpa.free(fip_path);

    {
        // Make sure the symlink for the 'fip-<language>' binary in the global 'bin' path exists
        const bin_path = try gpa.print("{0s}{1c}bin{1c}fip-{2s}", .{ toolchain_path, std.fs.path.sep, language.? });
        defer gpa.free(bin_path);

        const active_path = try gpa.print("{0s}{1c}{2s}{1c}active{1c}fip-{2s}", .{ fip_path, std.fs.path.sep, language.? });
        defer gpa.free(active_path);

        std.Io.Dir.cwd().symLink(io, active_path, bin_path, .{}) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }

    // Check if the to-be-installed version is already installed
    const already_installed: bool = blk: for ((try State.get(io, gpa, arena, toolchain_path)).fip_installed) |installed| {
        if (!std.mem.eql(u8, installed.language, language.?)) {
            continue;
        }
        for (installed.versions) |ver| {
            if (std.mem.eql(u8, ver, release.?.version)) {
                break :blk true;
            }
        }
    } else false;
    if (already_installed) {
        try stdout.print("Version '{s}' is already installed. Do you want to re-install it? [y/N] ", .{release.?.version});
        var out_buffer: [16]u8 = @splat(0);
        var out: std.Io.Writer = .fixed(&out_buffer);
        out_buffer[try stdin.streamDelimiter(&out, '\n')] = '\n';
        switch (out_buffer[0]) {
            'y', 'Y' => {},
            'n', 'N', '\n' => return 0,
            else => {
                std.log.err("Expected one of 'y', 'Y', 'n' or 'N' but got '{c}'", .{out_buffer[0]});
                return 1;
            },
        }
    }

    if (try getPlatformArtifact(release.?)) |artifact| {
        try installPlatformArtifact(io, gpa, artifact, toolchain_path, language.?, release.?.version);
    } else {
        std.log.err("Could not find suitable platform for this system: {s}-{s}", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag) });
        return 1;
    }
    try State.addFipInstalled(io, gpa, toolchain_path, language.?, release.?.version);
    return 0;
}

fn getPlatformArtifact(release: Registry.Fip.Module.Release) !?Registry.Fip.Module.Release.Platform {
    for (release.platforms) |platform| {
        var split_iterator = std.mem.splitScalar(u8, platform.platform, '-');
        const arch = blk2: {
            const arch_str = split_iterator.next() orelse {
                std.log.err("Platform string does not start with architecture: {s}", .{platform.platform});
                return null;
            };
            break :blk2 std.meta.stringToEnum(std.Target.Cpu.Arch, arch_str) orelse {
                std.log.err("Invalid architecture detected in registry: {s}", .{arch_str});
                return null;
            };
        };
        const os = blk2: {
            const platform_str = split_iterator.next() orelse {
                std.log.err("Artifact string does not end with platform: {s}", .{platform.platform});
                return null;
            };
            break :blk2 std.meta.stringToEnum(std.Target.Os.Tag, platform_str) orelse {
                std.log.err("Invalid platform detected in registry: {s}", .{platform_str});
                return null;
            };
        };
        std.debug.assert(split_iterator.next() == null);
        if (builtin.cpu.arch != arch) {
            continue;
        }
        if (builtin.os.tag != os) {
            continue;
        }
        return platform;
    }
    return null;
}

fn installPlatformArtifact(
    io: std.Io,
    allocator: std.mem.Allocator,
    artifact: Registry.Fip.Module.Release.Platform,
    toolchain_path: []const u8,
    language: []const u8,
    version: []const u8,
) !void {
    const sep = std.Io.Dir.path.sep;
    const fip_path = try allocator.print("{s}{c}fip", .{ toolchain_path, sep });
    defer allocator.free(fip_path);
    try std.Io.Dir.cwd().createDirPath(io, fip_path);

    const fip_language_path = try allocator.print("{s}{c}{s}", .{ fip_path, sep, language });
    defer allocator.free(fip_language_path);
    try std.Io.Dir.cwd().createDirPath(io, fip_language_path);

    const fip_install_path = try allocator.print("{s}{c}{s}", .{ fip_language_path, sep, version });
    defer allocator.free(fip_install_path);
    try std.Io.Dir.cwd().createDirPath(io, fip_install_path);
    errdefer std.Io.Dir.cwd().deleteTree(io, fip_install_path) catch @panic("Dir Deletion Failed");

    const ext: []const u8 = if (builtin.os.tag == .windows) ".exe" else "";

    const fip_bin_path = try allocator.print("{s}{c}fip-{s}{s}", .{ fip_install_path, sep, language, ext });
    defer allocator.free(fip_bin_path);

    try net.downloadFile(io, allocator, artifact.url, fip_bin_path);
    try net.checkFileIntegrity(io, allocator, fip_bin_path, artifact.shasum);

    if (builtin.os.tag != .windows) {
        const flintc_file = try std.Io.Dir.cwd().openFile(io, fip_bin_path, .{});
        defer flintc_file.close(io);
        try flintc_file.setPermissions(io, .executable_file);
    }
}

fn update(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    stdin: *std.Io.Reader,
    stdout: *std.Io.Writer,
    language: ?[]const u8,
    version: ?[]const u8,
) !u8 {
    const fip_version = if (version) |ver| ver else blk: {
        if ((try State.get(io, gpa, arena, toolchain_path)).toolchain_active) |active| {
            for ((try Registry.get(io, gpa, arena, toolchain_path)).toolchain) |toolchain| {
                if (std.mem.eql(u8, toolchain.version, active)) {
                    break :blk toolchain.fip_version;
                }
            }
        } else {
            std.log.err("No active Flint toolchain detected, 'fip update' thus requires setting the <fip-version> argument", .{});
            return 1;
        }
        unreachable;
    };
    for ((try Registry.get(io, gpa, arena, toolchain_path)).fip) |fip| {
        if (!std.mem.eql(u8, fip.version, fip_version)) {
            continue;
        }
        for (fip.modules) |module| {
            if (language) |lang| {
                if (!std.mem.eql(u8, module.language, lang)) {
                    continue;
                }
            }
            var installed: std.ArrayList([]const u8) = .empty;
            defer installed.deinit(gpa);
            for ((try State.get(io, gpa, arena, toolchain_path)).fip_installed) |fip_installed| {
                if (!std.mem.eql(u8, fip_installed.language, module.language)) {
                    continue;
                }
                for (fip_installed.versions) |ver| {
                    if (isReleaseForFipVersion(ver, fip.version)) {
                        try installed.append(gpa, try arena.dupe(u8, ver));
                    }
                }
            }
            if (installed.items.len == 0) {
                // There are no IM versions installed compatible with this language + FIP version, so no need to update them
                continue;
            }
            const newest_im_version = try getNewestIMVersionFromFipVersionAndLanguage(
                io,
                gpa,
                arena,
                toolchain_path,
                module.language,
                fip_version,
            ) orelse continue;

            // Install newest version if not already present
            const is_newest_installed = for (installed.items) |installed_version| {
                if (std.mem.eql(u8, installed_version, newest_im_version)) {
                    break true;
                }
            } else false;
            if (is_newest_installed) {
                std.log.info("No new 'fip-{s}' version available, newest version is still {s}", .{ module.language, newest_im_version });
            } else {
                const res = try install(io, gpa, arena, toolchain_path, stdin, stdout, module.language, newest_im_version);
                if (res != 0) {
                    return res;
                }
            }
            var res = try State.setActiveFip(io, gpa, arena, toolchain_path, module.language, newest_im_version);
            if (res != 0) {
                return res;
            }

            // Delete all older versions, if present
            for (installed.items) |old_version| {
                if (std.mem.eql(u8, old_version, newest_im_version)) {
                    continue;
                }
                res = try remove(io, gpa, arena, toolchain_path, stdout, module.language, old_version);
                if (res != 0) {
                    return res;
                }
            }
        }
    }
    return 0;
}

fn isReleaseForFipVersion(release_version: []const u8, fip_version: []const u8) bool {
    return release_version.len > fip_version.len and
        std.mem.startsWith(u8, release_version, fip_version) and
        release_version[fip_version.len] == '-';
}

fn getNewestIMVersionFromFipVersionAndLanguage(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    language: []const u8,
    fip_version: []const u8,
) !?[]const u8 {
    for ((try Registry.get(io, gpa, arena, toolchain_path)).fip) |fip| {
        if (!std.mem.eql(u8, fip.version, fip_version)) {
            continue;
        }
        for (fip.modules) |module| {
            if (std.mem.eql(u8, module.language, language) and module.releases.len > 0) {
                return module.releases[0].version;
            }
        }
    }
    return null;
}

fn remove(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    stdout: *std.Io.Writer,
    language: ?[]const u8,
    version: ?[]const u8,
) !u8 {
    _ = io;
    _ = gpa;
    _ = arena;
    _ = toolchain_path;
    _ = stdout;
    _ = language;
    _ = version;
    std.log.debug("'remove' command not implemented yet", .{});
    return 1;
}
