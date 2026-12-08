const std = @import("std");
const builtin = @import("builtin");
const clap = @import("clap");

const defines = @import("defines");

const extract = @import("extract.zig");
const net = @import("net.zig");
const fip_cmd = @import("fip_cmd.zig");
const target_cmd = @import("target_cmd.zig");
const init_cmd = @import("init_cmd.zig");
const fetch_cmd = @import("fetch_cmd.zig");

const Registry = @import("Registry.zig");
const State = @import("State.zig");
const Toml = @import("Toml.zig");

const SubCommand = enum {
    help,
    // Other toolchain-related commands
    fip,
    target,
    // Core commands
    list,
    update,
    upgrade,
    remove,
    @"switch",
    install,
    // Build-related commands
    init,
    fetch,
    build,
};
const parsers = .{
    .command = clap.parsers.enumeration(SubCommand),
    .version = clap.parsers.string,
};
const params = clap.parseParamsComptime(
    \\-h, --help    Display this help and exit
    \\-v, --version Display the version information and exit
    \\<command>     The command to execute
);
const version_params = clap.parseParamsComptime(
    \\<version>     The Flint version to manage
);

fn getToolchainPath(io: std.Io, allocator: std.mem.Allocator, environ_map: *const std.process.Environ.Map) ![]const u8 {
    return switch (builtin.os.tag) {
        .windows => blk: {
            const localappdata = environ_map.get("LOCALAPPDATA") orelse {
                std.log.err("Failed to get environment variable '%LOCALAPPDATA%'", .{});
                return error.GetToolchainPathFailed;
            };
            const full_path = try std.fmt.allocPrint(allocator, "{s}\\Flint\\Toolchain", .{localappdata});
            try std.Io.Dir.cwd().createDirPath(io, full_path);
            break :blk full_path;
        },
        .linux => blk: {
            const full_path =
                if (environ_map.get("XDG_DATA_HOME")) |xdg_data_home|
                    try std.fmt.allocPrint(allocator, "{s}/flint", .{xdg_data_home})
                else if (environ_map.get("HOME")) |home|
                    try std.fmt.allocPrint(allocator, "{s}/.local/share/flint", .{home})
                else {
                    std.log.err("Failed to get either environment variable '$XDG_DATA_HOME' or '$HOME'", .{});
                    return error.GetToolchainPathFailed;
                };
            try std.Io.Dir.cwd().createDirPath(io, full_path);
            break :blk full_path;
        },
        else => @panic("Unsupported OS"),
    };
}

pub fn main(init: std.process.Init) !u8 {
    // Allocator when I need more stack-frames visible, for example when fixing memory leaks
    // var gpa: std.heap.DebugAllocator(.{
    //     .stack_trace_frames = 20,
    // }) = .init;
    // defer std.debug.assert(gpa.deinit() == .ok);
    // const allocator = gpa.allocator();
    const allocator = init.gpa;

    var stdin_buffer: [16]u8 = @splat(0);
    var stdin_reader = std.Io.File.stdin().reader(init.io, &stdin_buffer);
    const stdin = &stdin_reader.interface;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &.{});
    const stdout = &stdout_writer.interface;
    var stderr_writer = std.Io.File.stderr().writer(init.io, &.{});
    const stderr = &stderr_writer.interface;

    // Set output to UTF-8 on windows
    if (builtin.os.tag == .windows) {
        const Api = struct {
            const CP_UTF8: u32 = 65001;
            extern "kernel32" fn SetConsoleOutputCP(code_page: u32) callconv(.winapi) i32;
        };
        if (Api.SetConsoleOutputCP(Api.CP_UTF8) == 0) {
            std.log.warn("Could not set console output code page to UTF-8", .{});
        }
    }

    const toolchain_path = try getToolchainPath(init.io, allocator, init.environ_map);
    defer allocator.free(toolchain_path);

    defer Registry.deinit();
    defer State.deinit(allocator);
    defer Toml.deinit();

    var iter = try init.minimal.args.iterateAllocator(allocator);
    defer iter.deinit();

    if (!iter.skip()) {
        unreachable;
    }
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const command_arg: []const u8 = if (argv.len > 1) argv[1] else "<missing>";

    var diag_clap = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &params, parsers, &iter, .{
        .diagnostic = &diag_clap,
        .allocator = allocator,
        .terminating_positional = 0,
    }) catch {
        std.log.err("Invalid <command>: {s}", .{command_arg});
        try printHelp(stderr);
        return 1;
    };
    defer res.deinit();

    if (res.args.help != 0) {
        try printHelp(stdout);
        return 0;
    }
    if (res.args.version != 0) {
        try stdout.print("flint v{s} ({s}, {s})\n", .{ defines.version, defines.hash, defines.date });
        try stdout.flush();
        return 0;
    }

    const command = res.positionals[0] orelse {
        std.log.err("Missing required argument <command>", .{});
        try printHelp(stderr);
        return 1;
    };
    var version: []const u8 = switch (command) {
        .help, .fip, .target, .list, .update, .upgrade => &.{},
        .install, .remove, .@"switch" => blk: {
            var version_res = try clap.parseEx(clap.Help, &version_params, parsers, &iter, .{
                .diagnostic = &diag_clap,
                .allocator = allocator,
                .terminating_positional = 0,
            });
            defer version_res.deinit();
            const _version = version_res.positionals[0] orelse if (command == .install)
                try Registry.getNewestToolchainVersion(init.io, allocator, init.arena.allocator(), toolchain_path)
            else {
                std.log.err("Missing required argument <version> for '{s}' command", .{@tagName(command)});
                try printHelp(stderr);
                return 1;
            };

            if (command == .remove or command == .@"switch") {
                // We dont need to verify the version and consolidate the registry, as for these commands the information whether
                // they are installed at all is enough
                break :blk _version;
            }
            const version_found: bool = blk2: for ((try Registry.get(init.io, allocator, init.arena.allocator(), toolchain_path)).toolchain) |toolchain| {
                if (std.mem.eql(u8, toolchain.version, _version)) {
                    break :blk2 true;
                }
            } else false;
            if (!version_found) {
                std.log.err("Version '{s}' is not a known Flint versions.", .{_version});
                std.log.info("Execute 'flint list' to list all available versions.", .{});
                return 1;
            }

            break :blk _version;
        },
        .init, .fetch, .build => &.{},
    };
    var continuation: ?SubCommand = null;
    var active: ?[]const u8 = null;
    defer if (active) |a| {
        allocator.free(a);
    };
    sw: switch (command) {
        .help => {
            try printHelp(stdout);
            return 0;
        },
        .fip => return fip_cmd.main(init.io, allocator, init.arena.allocator(), toolchain_path, iter),
        .target => return target_cmd.main(init.io, allocator, init.arena.allocator(), toolchain_path, iter),
        .list => {
            const toolchains = (try Registry.get(init.io, allocator, init.arena.allocator(), toolchain_path)).toolchain;
            try stdout.writeAll("Available Flint versions:\n");
            for (toolchains, 1..) |toolchain, next| {
                if (next < toolchains.len) {
                    try stdout.print(" ├─ {s}", .{toolchain.version});
                } else {
                    try stdout.print(" └─ {s}", .{toolchain.version});
                }
                for ((try State.get(init.io, allocator, init.arena.allocator(), toolchain_path)).toolchain_installed) |installed| {
                    if (std.mem.eql(u8, installed, toolchain.version)) {
                        try stdout.writeAll(" [installed]");
                        break;
                    }
                }
                if ((try State.get(init.io, allocator, init.arena.allocator(), toolchain_path)).toolchain_active) |a| {
                    if (std.mem.eql(u8, a, toolchain.version)) {
                        try stdout.writeAll(" [active]");
                    }
                }
                try stdout.writeByte('\n');
            }
            try stdout.flush();
            return 0;
        },
        .update => {
            const old_newest: []const u8 = try allocator.dupe(u8, (try Registry.getNewestToolchainVersion(
                init.io,
                allocator,
                init.arena.allocator(),
                toolchain_path,
            )));
            defer allocator.free(old_newest);
            try Registry.delete(init.io, allocator, toolchain_path);
            const new_newest = try Registry.getNewestToolchainVersion(init.io, allocator, init.arena.allocator(), toolchain_path);
            if (std.mem.eql(u8, old_newest, new_newest)) {
                std.log.info("No new Flint version available, newest version is still {s}", .{old_newest});
            } else {
                try stdout.print("New Flint version found: '{s}'. Do you want to execute 'flint upgrade' now? [y/N] ", .{new_newest});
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
                version = try Registry.getNewestToolchainVersion(init.io, allocator, init.arena.allocator(), toolchain_path);
                continue :sw .upgrade;
            }
            return 0;
        },
        .upgrade => {
            if (continuation) |prev| switch (prev) {
                .install => {
                    // Now that the newest version is installed, we can remove the currently active version
                    if (active) |curr| {
                        if (std.mem.eql(u8, curr, version)) {
                            // We try to switch to the already active version, removing that would be a bug, so we just switch
                            continuation = null;
                            continue :sw .@"switch";
                        }
                        version = curr;
                        continuation = .upgrade;
                        continue :sw .remove;
                    } else {
                        continuation = null;
                        continue :sw .@"switch";
                    }
                },
                .remove => {
                    // Now that we have removed the previous version we can switch to the newest version it
                    version = try Registry.getNewestToolchainVersion(init.io, allocator, init.arena.allocator(), toolchain_path);
                    continuation = null;
                    continue :sw .@"switch";
                },
                else => @panic("Unrecognized continuation sequence"),
            } else {
                // First install newest version
                continuation = .upgrade;
                active =
                    if ((try State.get(init.io, allocator, init.arena.allocator(), toolchain_path)).toolchain_active) |a|
                        try allocator.dupe(u8, a)
                    else
                        null;
                try Registry.delete(init.io, allocator, toolchain_path);
                version = try Registry.getNewestToolchainVersion(init.io, allocator, init.arena.allocator(), toolchain_path);
                continue :sw .install;
            }
        },
        .remove => {
            try State.removeToolchainInstalled(init.io, allocator, init.arena.allocator(), toolchain_path, version);
            if (continuation) |next| {
                continuation = .remove;
                continue :sw next;
            }
            return 0;
        },
        .@"switch" => {
            try State.setActiveToolchain(init.io, allocator, init.arena.allocator(), toolchain_path, version);
            return 0;
        },
        .install => {
            // Start by checking if the global `bin` directory exists, if not create it and fill it
            {
                const bin_path = try init.gpa.print("{s}{c}bin", .{ toolchain_path, std.fs.path.sep });
                defer init.gpa.free(bin_path);
                const bin_flintc = try init.gpa.print("{s}{c}flintc", .{ bin_path, std.fs.path.sep });
                defer init.gpa.free(bin_flintc);
                const bin_fls = try init.gpa.print("{s}{c}fls", .{ bin_path, std.fs.path.sep });
                defer init.gpa.free(bin_fls);

                const active_flintc = try init.gpa.print("{0s}{1c}toolchain{1c}active{1c}flintc", .{ toolchain_path, std.fs.path.sep });
                defer init.gpa.free(active_flintc);
                const active_fls = try init.gpa.print("{0s}{1c}toolchain{1c}active{1c}fls", .{ toolchain_path, std.fs.path.sep });
                defer init.gpa.free(active_fls);

                std.Io.Dir.cwd().createDir(init.io, bin_path, .default_dir) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
                std.Io.Dir.cwd().symLink(init.io, active_flintc, bin_flintc, .{}) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
                std.Io.Dir.cwd().symLink(init.io, active_fls, bin_fls, .{}) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
            }
            // Check if the to-be-installed version is already installed
            const already_installed: bool = blk: for ((try State.get(
                init.io,
                allocator,
                init.arena.allocator(),
                toolchain_path,
            )).toolchain_installed) |installed| {
                if (std.mem.eql(u8, installed, version)) {
                    break :blk true;
                }
            } else false;
            if (already_installed) {
                try stdout.print("Version '{s}' is already installed. Do you want to re-install it? [y/N] ", .{version});
                var out_buffer: [16]u8 = @splat(0);
                var out: std.Io.Writer = .fixed(&out_buffer);
                out_buffer[try stdin.streamDelimiter(&out, '\n')] = '\n';
                switch (out_buffer[0]) {
                    'y', 'Y' => {},
                    'n', 'N', '\n' => if (continuation) |next| {
                        continuation = .install;
                        continue :sw next;
                    } else {
                        return 0;
                    },
                    else => {
                        std.log.err("Expected one of 'y', 'Y', 'n' or 'N' but got '{c}'", .{out_buffer[0]});
                        return 1;
                    },
                }
            }

            const toolchain = try Registry.getToolchainFromVersion(version);
            if (try getPlatformArtifacts(toolchain)) |artifacts| {
                try installPlatformArtifacts(init.io, allocator, artifacts, toolchain_path, version);
            } else {
                std.log.err("Could not find suitable platform for this system: {s}-{s}", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag) });
                return 1;
            }
            if (toolchain.bundles.len > 0) {
                try installBundle(init.io, allocator, &toolchain.bundles[0], toolchain_path);
                try State.addBundleInstalled(init.io, allocator, toolchain_path, toolchain.bundles[0].id);
            }

            try State.addToolchainInstalled(init.io, allocator, toolchain_path, version);

            if (continuation) |next| {
                continuation = .install;
                continue :sw next;
            }
            return 0;
        },
        .init => return init_cmd.main(init.io, allocator, iter),
        .fetch => {
            const exit_code = try fetch_cmd.main(init.io, init.environ_map, allocator, init.arena.allocator());
            if (exit_code != 0) {
                return exit_code;
            }
            if (continuation) |next| {
                continuation = .fetch;
                continue :sw next;
            }
            return exit_code;
        },
        .build => {
            // First fetch and then build
            if (continuation) |prev| {
                std.debug.assert(prev == .fetch);
                var args: std.ArrayList([]const u8) = .empty;
                defer args.deinit(init.gpa);

                try args.append(init.gpa, "flintc");
                if ((try Toml.get(init.io, init.arena.allocator(), "flint.toml")).config.main) |main_file| {
                    try args.append(init.gpa, main_file);
                } else {
                    std.log.err("Cannot execute 'flint build' without '[config].main' field set in 'flint.toml'", .{});
                    return 1;
                }
                while (iter.next()) |next| {
                    try args.append(init.gpa, next);
                }

                const compile_cmd = try std.process.run(init.gpa, init.io, .{
                    .argv = args.items,
                });
                try stdout.writeAll(compile_cmd.stdout);
                try stderr.writeAll(compile_cmd.stderr);
                init.gpa.free(compile_cmd.stdout);
                init.gpa.free(compile_cmd.stderr);
                return compile_cmd.term.exited;
            }
            continuation = .build;
            continue :sw .fetch;
        },
    }
    unreachable;
}

fn printHelp(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Usage: flint <command>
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
        \\  You can use '-h' or '--help' on any subcommand to get additional information
        \\
        \\Available commands are:
        \\  help                Print this help message
        \\  fip                 Manage installations of Flint Interop Modules like 'fip-c'
        \\  target              Manage target toolchains installations
        \\
        \\  list                List all available and installed versions of Flint
        \\  update              Check for updates of Flint (force-fetches the 'registry.zon' file)
        \\  upgrade             Installs the newest Flint version and uninstalls the version currently in use
        \\  remove <version>    Remove a specific version of Flint
        \\  switch <version>    Use specific version of Flint
        \\  install [<version>] Install a specific version of Flint (just installs the newest Flint version if
        \\                      no version is provided)
        \\
        \\  init                Initialize a new empty Flint project in the current working directory
        \\  fetch               Fetch all external dependencies described in the 'flint.toml' file
        \\  build               Build the Flint project from the information found in the '[build]' section of
        \\                      the 'flint.toml' file
        \\
    );
    try writer.flush();
}

fn getPlatformArtifacts(toolchain: *const Registry.Toolchain) !?Registry.Toolchain.Platform {
    for (toolchain.platforms) |platform| {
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

fn installPlatformArtifacts(
    io: std.Io,
    allocator: std.mem.Allocator,
    artifacts: Registry.Toolchain.Platform,
    toolchain_path: []const u8,
    version: []const u8,
) !void {
    const sep = std.Io.Dir.path.sep;
    const toolchain_versions_path = try std.fmt.allocPrint(allocator, "{s}{c}toolchain", .{ toolchain_path, sep });
    defer allocator.free(toolchain_versions_path);
    try std.Io.Dir.cwd().createDirPath(io, toolchain_versions_path);

    const toolchain_install_path = try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ toolchain_versions_path, sep, version });
    defer allocator.free(toolchain_install_path);
    try std.Io.Dir.cwd().createDirPath(io, toolchain_install_path);
    errdefer std.Io.Dir.cwd().deleteTree(io, toolchain_install_path) catch @panic("Dir Deletion Failed");

    const ext: []const u8 = if (builtin.os.tag == .windows) ".exe" else "";

    const flintc_bin_path = try std.fmt.allocPrint(allocator, "{s}{c}flintc{s}", .{ toolchain_install_path, sep, ext });
    defer allocator.free(flintc_bin_path);

    const fls_bin_path = try std.fmt.allocPrint(allocator, "{s}{c}fls{s}", .{ toolchain_install_path, sep, ext });
    defer allocator.free(fls_bin_path);

    try net.downloadFile(io, allocator, artifacts.flintc.url, flintc_bin_path);
    try net.checkFileIntegrity(io, allocator, flintc_bin_path, artifacts.flintc.shasum);

    try net.downloadFile(io, allocator, artifacts.fls.url, fls_bin_path);
    try net.checkFileIntegrity(io, allocator, fls_bin_path, artifacts.fls.shasum);

    if (builtin.os.tag != .windows) {
        const flintc_file = try std.Io.Dir.cwd().openFile(io, flintc_bin_path, .{});
        defer flintc_file.close(io);
        try flintc_file.setPermissions(io, .executable_file);

        const fls_file = try std.Io.Dir.cwd().openFile(io, fls_bin_path, .{});
        defer fls_file.close(io);
        try fls_file.setPermissions(io, .executable_file);
    }
}

fn installBundle(io: std.Io, allocator: std.mem.Allocator, bundle: *const Registry.Toolchain.Bundle, toolchain_path: []const u8) !void {
    const sep = std.Io.Dir.path.sep;

    const bundles_dir = try std.fmt.allocPrint(allocator, "{s}{c}bundles", .{ toolchain_path, sep });
    defer allocator.free(bundles_dir);
    try std.Io.Dir.cwd().createDirPath(io, bundles_dir);

    const bundle_dir = try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ bundles_dir, sep, bundle.id });
    defer allocator.free(bundle_dir);
    try std.Io.Dir.cwd().deleteTree(io, bundle_dir);
    try std.Io.Dir.cwd().createDirPath(io, bundle_dir);

    const bundle_file = try std.fmt.allocPrint(allocator, "{s}.tar.gz", .{bundle_dir});
    defer allocator.free(bundle_file);

    const bundle_url = try std.fmt.allocPrint(allocator, "https://github.com/flint-lang/flint/releases/download/bundles/{s}.tar.gz", .{bundle.id});
    defer allocator.free(bundle_url);

    try net.downloadFile(io, allocator, bundle_url, bundle_file);
    try net.checkFileIntegrity(io, allocator, bundle_file, bundle.shasum);

    try extract.tarGz(io, allocator, bundle_file, bundle_dir, 1);
}
