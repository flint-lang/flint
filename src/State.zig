const std = @import("std");
const builtin = @import("builtin");

const Self = @This();
const Registry = @import("Registry.zig");
const Triple = @import("target_cmd.zig").Triple;

const FipActive = struct {
    language: []const u8,
    version: []const u8,
};
const FipInstalled = struct {
    language: []const u8,
    versions: [][]const u8,
};

var state: ?Self = null;

toolchain_active: ?[]const u8,
toolchain_installed: [][]const u8,
bundle_active: ?[]const u8,
bundle_installed: [][]const u8,
fip_active: []FipActive,
fip_installed: []FipInstalled,
installed_targets: []Triple,

pub fn get(io: std.Io, allocator: std.mem.Allocator, arena: std.mem.Allocator, toolchain_path: []const u8) !Self {
    if (state) |s| {
        return s;
    }

    const state_path: []const u8 = switch (builtin.os.tag) {
        .windows => try allocator.print("{s}\\state.zon", .{toolchain_path}),
        .linux => try allocator.print("{s}/state.zon", .{toolchain_path}),
        else => @panic("Unsupported OS"),
    };
    defer allocator.free(state_path);
    const state_file_content = std.Io.Dir.cwd().readFileAlloc(io, state_path, allocator, .unlimited) catch blk: {
        const file: std.Io.File = try std.Io.Dir.cwd().createFile(io, state_path, .{});
        var file_writer = file.writer(io, &.{});
        try file_writer.interface.writeAll(
            \\.{
            \\    .toolchain_active = null,
            \\    .toolchain_installed = .{},
            \\    .bundle_active = null,
            \\    .bundle_installed = .{},
            \\    .fip_active = .{},
            \\    .fip_installed = .{},
            \\    .installed_targets = .{},
            \\}
            \\
        );
        try file_writer.interface.flush();
        file.close(io);
        break :blk try std.Io.Dir.cwd().readFileAlloc(io, state_path, allocator, .unlimited);
    };
    defer allocator.free(state_file_content);
    const state_file_content_z = try allocator.dupeSentinel(u8, state_file_content, 0);
    defer allocator.free(state_file_content_z);

    var diag_zon: std.zon.parse.Diagnostics = undefined;
    errdefer diag_zon.log("state.zon");
    state = try std.zon.parse.fromSlice(Self, .{
        .gpa = allocator,
        .arena = arena,
        .source = state_file_content_z,
        .diagnostics = &diag_zon,
    });

    // Manually clone the fields because they may be changed at runtime later on
    if (state.?.toolchain_active) |active| {
        state.?.toolchain_active = try allocator.dupe(u8, active);
    }
    const new_toolchain = try allocator.alloc([]const u8, state.?.toolchain_installed.len);
    for (0..state.?.toolchain_installed.len) |i| {
        new_toolchain[i] = try allocator.dupe(u8, state.?.toolchain_installed[i]);
    }
    state.?.toolchain_installed = new_toolchain;

    if (state.?.bundle_active) |active| {
        state.?.bundle_active = try allocator.dupe(u8, active);
    }
    const new_bundle = try allocator.alloc([]const u8, state.?.bundle_installed.len);
    for (0..state.?.bundle_installed.len) |i| {
        new_bundle[i] = try allocator.dupe(u8, state.?.bundle_installed[i]);
    }
    state.?.bundle_installed = new_bundle;

    const new_fip_active = try allocator.alloc(FipActive, state.?.fip_active.len);
    for (state.?.fip_active, 0..) |active, i| {
        new_fip_active[i] = .{
            .language = try allocator.dupe(u8, active.language),
            .version = try allocator.dupe(u8, active.version),
        };
    }
    state.?.fip_active = new_fip_active;

    const new_fip_installed = try allocator.alloc(FipInstalled, state.?.fip_installed.len);
    for (state.?.fip_installed, 0..) |installed, i| {
        new_fip_installed[i] = .{
            .language = try allocator.dupe(u8, installed.language),
            .versions = try allocator.alloc([]const u8, installed.versions.len),
        };
        for (installed.versions, 0..) |version, j| {
            new_fip_installed[i].versions[j] = try allocator.dupe(u8, version);
        }
    }
    state.?.fip_installed = new_fip_installed;

    const new_targets = try allocator.alloc(Triple, state.?.installed_targets.len);
    for (0..state.?.installed_targets.len) |i| {
        new_targets[i] = state.?.installed_targets[i];
    }
    state.?.installed_targets = new_targets;

    return state.?;
}

pub fn deinit(allocator: std.mem.Allocator) void {
    if (state == null) {
        return;
    }
    if (state.?.toolchain_active) |active| {
        allocator.free(active);
    }
    for (state.?.toolchain_installed) |installed| {
        allocator.free(installed);
    }
    allocator.free(state.?.toolchain_installed);
    if (state.?.bundle_active) |active| {
        allocator.free(active);
    }
    for (state.?.bundle_installed) |installed| {
        allocator.free(installed);
    }
    allocator.free(state.?.bundle_installed);
    for (state.?.fip_active) |active| {
        allocator.free(active.language);
        allocator.free(active.version);
    }
    allocator.free(state.?.fip_active);
    for (state.?.fip_installed) |installed| {
        allocator.free(installed.language);
        for (installed.versions) |version| {
            allocator.free(version);
        }
        allocator.free(installed.versions);
    }
    allocator.free(state.?.fip_installed);
    allocator.free(state.?.installed_targets);
    state = null;
}

pub fn dump(writer: *std.Io.Writer) !void {
    if (state == null) {
        try writer.writeAll(".{}\n");
        try writer.flush();
        return;
    }

    if (state.?.toolchain_active == null) {
        try writer.writeAll(
            \\.{
            \\    .toolchain_active = null,
            \\
        );
    } else {
        try writer.print(
            \\.{{
            \\    .toolchain_active = {q},
            \\
        , .{state.?.toolchain_active.?});
    }
    if (state.?.toolchain_installed.len == 0) {
        try writer.writeAll(
            \\    .toolchain_installed = .{},
            \\
        );
    } else {
        try writer.writeAll(
            \\    .toolchain_installed = .{
            \\
        );
        for (state.?.toolchain_installed) |installed| {
            try writer.print(
                \\        {q},
                \\
            , .{installed});
        }
        try writer.writeAll(
            \\    },
            \\
        );
    }

    if (state.?.bundle_active == null) {
        try writer.writeAll(
            \\    .bundle_active = null,
            \\
        );
    } else {
        try writer.print(
            \\    .bundle_active = {q},
            \\
        , .{state.?.bundle_active.?});
    }
    if (state.?.bundle_installed.len == 0) {
        try writer.writeAll(
            \\    .bundle_installed = .{},
            \\
        );
    } else {
        try writer.writeAll(
            \\    .bundle_installed = .{
            \\
        );
        for (state.?.bundle_installed) |installed| {
            try writer.print(
                \\        {q},
                \\
            , .{installed});
        }
        try writer.writeAll(
            \\    },
            \\
        );
    }

    if (state.?.fip_active.len == 0) {
        try writer.writeAll(
            \\    .fip_active = .{},
            \\
        );
    } else {
        try writer.writeAll(
            \\    .fip_active = .{
            \\
        );
        for (state.?.fip_active) |active| {
            try writer.print(
                \\        .{{
                \\            .language = {q},
                \\            .version = {q},
                \\        }},
                \\
            , active);
        }
        try writer.writeAll(
            \\    },
            \\
        );
    }

    if (state.?.fip_installed.len == 0) {
        try writer.writeAll(
            \\    .fip_installed = .{},
            \\
        );
    } else {
        try writer.writeAll(
            \\    .fip_installed = .{
            \\
        );
        for (state.?.fip_installed) |installed| {
            try writer.print(
                \\        .{{
                \\            .language = {q},
                \\
            , .{installed.language});
            if (installed.versions.len == 0) {
                try writer.writeAll(
                    \\            .versions = .{},
                    \\
                );
            } else {
                try writer.writeAll(
                    \\            .versions = .{
                    \\
                );
                for (installed.versions) |version| {
                    try writer.print(
                        \\                {q},
                        \\
                    , .{version});
                }
                try writer.writeAll(
                    \\            },
                    \\
                );
            }
            try writer.writeAll(
                \\        },
                \\
            );
        }
        try writer.writeAll(
            \\    },
            \\
        );
    }

    try writer.writeAll(
        \\    .installed_targets = .{
    );
    if (state.?.installed_targets.len == 0) {
        try writer.writeAll(
            \\},
            \\
        );
    } else {
        for (state.?.installed_targets) |target| {
            try writer.print(
                \\
                \\        .{{ .arch = {}, .os = {}, .abi = {} }},
            , target);
        }
        try writer.writeAll(
            \\
            \\    },
            \\
        );
    }

    try writer.writeAll(
        \\}
        \\
    );
}

pub fn addToolchainInstalled(io: std.Io, allocator: std.mem.Allocator, toolchain_path: []const u8, new: []const u8) !void {
    std.debug.assert(state != null);
    if (state.?.toolchain_active == null) {
        // Use newly installed version if it is the first version to install
        state.?.toolchain_active = try allocator.dupe(u8, new);
    }

    for (state.?.toolchain_installed) |installed| {
        if (std.mem.eql(u8, new, installed)) {
            // Already present, we dont need to add it to the list
            break;
        }
    } else {
        // Newly added, so we need to add it to the list
        state.?.toolchain_installed = try allocator.realloc(state.?.toolchain_installed, state.?.toolchain_installed.len + 1);
        state.?.toolchain_installed[state.?.toolchain_installed.len - 1] = try allocator.dupe(u8, new);
    }

    try save(io, allocator, toolchain_path);
}

pub fn addBundleInstalled(io: std.Io, allocator: std.mem.Allocator, toolchain_path: []const u8, id: []const u8) !void {
    std.debug.assert(state != null);
    if (state.?.bundle_active == null) {
        // Use newly installed version if it is the first version to install
        state.?.bundle_active = try allocator.dupe(u8, id);
    }

    for (state.?.bundle_installed) |installed| {
        if (std.mem.eql(u8, id, installed)) {
            // Already present, we dont need to add it to the list
            break;
        }
    } else {
        // Newly added, so we need to add it to the list, but we insert it sorted
        var insert: usize = 0;
        for (state.?.bundle_installed) |installed| {
            switch (std.mem.order(u8, id, installed)) {
                .lt => {},
                .eq => unreachable,
                .gt => break,
            }
            insert += 1;
        }
        state.?.bundle_installed = try allocator.realloc(state.?.bundle_installed, state.?.bundle_installed.len + 1);
        @memmove(
            state.?.bundle_installed[(insert + 1)..state.?.bundle_installed.len],
            state.?.bundle_installed[insert..(state.?.bundle_installed.len - 1)],
        );
        state.?.bundle_installed[insert] = try allocator.dupe(u8, id);
    }
    try save(io, allocator, toolchain_path);
}

pub fn addTargetInstalled(io: std.Io, allocator: std.mem.Allocator, toolchain_path: []const u8, triple: Triple) !void {
    std.debug.assert(state != null);
    for (state.?.installed_targets) |target| {
        if (target.equals(triple)) {
            // Already present, we dont need to add it to the list
            break;
        }
    } else {
        // Newly added, so we need to add it to the list
        state.?.installed_targets = try allocator.realloc(state.?.installed_targets, state.?.installed_targets.len + 1);
        state.?.installed_targets[state.?.installed_targets.len - 1] = triple;
    }

    try save(io, allocator, toolchain_path);
}

pub fn addFipInstalled(io: std.Io, allocator: std.mem.Allocator, toolchain_path: []const u8, language: []const u8, version: []const u8) !void {
    std.debug.assert(state != null);
    for (state.?.fip_active) |*active| {
        if (std.mem.eql(u8, active.language, language)) {
            break;
        }
    } else {
        // No active version of FIP for that language, so we add it and set this version to the active one
        const active = &state.?.fip_active;
        active.* = try allocator.realloc(active.*, active.len + 1);
        active.*[active.len - 1].language = try allocator.dupe(u8, language);
        active.*[active.len - 1].version = try allocator.dupe(u8, version);
    }

    loop: for (state.?.fip_installed) |*installed| {
        if (!std.mem.eql(u8, installed.language, language)) {
            continue;
        }

        for (installed.versions) |ver| {
            if (std.mem.eql(u8, ver, version)) {
                // Already present, we dont need to add it to the list
                break :loop;
            }
        }
        // Newly added, so we need to add it to the list, but we insert it sorted
        var insert: usize = 0;
        for (installed.versions) |ver| {
            switch (std.mem.order(u8, ver, version)) {
                .lt => {},
                .eq => unreachable,
                .gt => break,
            }
            insert += 1;
        }
        installed.versions = try allocator.realloc(installed.versions, installed.versions.len + 1);
        @memmove(
            installed.versions[(insert + 1)..installed.versions.len],
            installed.versions[insert..(installed.versions.len - 1)],
        );
        installed.versions[insert] = try allocator.dupe(u8, version);
        break;
    } else {
        // Language not found in the installed list, so we need to add it to it
        const inst = &state.?.fip_installed;
        inst.* = try allocator.realloc(inst.*, inst.len + 1);
        inst.*[inst.len - 1].language = try allocator.dupe(u8, language);
        inst.*[inst.len - 1].versions = try allocator.alloc([]const u8, 1);
        inst.*[inst.len - 1].versions[0] = try allocator.dupe(u8, version);
    }
    try save(io, allocator, toolchain_path);
}

pub fn removeToolchainInstalled(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    version: []const u8,
) !void {
    const sep = std.fs.path.sep;
    _ = try get(io, allocator, arena, toolchain_path);

    var new_list: std.ArrayList([]const u8) = .empty;
    defer new_list.deinit(allocator);
    var removal_id: ?usize = null;
    for (state.?.toolchain_installed, 0..) |installed, i| {
        if (std.mem.eql(u8, version, installed)) {
            std.debug.assert(removal_id == null);
            removal_id = i;
            continue;
        }
        try new_list.append(allocator, installed);
    } else if (removal_id) |id| {
        const version_path = try allocator.print("{0s}{1c}toolchain{1c}{2s}", .{ toolchain_path, sep, version });
        defer allocator.free(version_path);
        try std.Io.Dir.cwd().deleteTree(io, version_path);
        allocator.free(state.?.toolchain_installed[id]);
    } else {
        std.log.err("Version '{0s}' is not installed and thus cannot be removed", .{version});
        return error.VersionNotPresent;
    }
    const new_list_slice = try new_list.toOwnedSlice(allocator);
    allocator.free(state.?.toolchain_installed);
    state.?.toolchain_installed = new_list_slice;

    if (state.?.toolchain_active) |active| {
        if (std.mem.eql(u8, version, active)) {
            // We are removing the currently active version, meaning that no version is active any more
            allocator.free(active);
            state.?.toolchain_active = null;
        }
    }

    // Remove all bundles installed from this toolchain, if present
    if (state.?.bundle_active != null or state.?.bundle_installed.len > 0) {
        for ((try Registry.get(io, allocator, arena, toolchain_path)).toolchain) |toolchain| {
            if (!std.mem.eql(u8, toolchain.version, version)) {
                continue;
            }
            for (toolchain.bundles) |bundle| {
                const bundle_dir = try allocator.print("{0s}{1c}bundles{1c}{2s}", .{ toolchain_path, sep, bundle.id });
                defer allocator.free(bundle_dir);
                try std.Io.Dir.cwd().deleteTree(io, bundle_dir);

                const bundle_file = try allocator.print("{0s}{1c}bundles{1c}{2s}.tar.gz", .{ toolchain_path, sep, bundle.id });
                defer allocator.free(bundle_file);
                std.Io.Dir.cwd().deleteFile(io, bundle_file) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
            break;
        }
    }

    try save(io, allocator, toolchain_path);
}

pub fn removeTargetInstalled(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    triple: Triple,
) !void {
    const sep = std.fs.path.sep;
    _ = try get(io, allocator, arena, toolchain_path);

    const triple_str = try triple.toString(allocator);
    defer allocator.free(triple_str);

    var new_list: std.ArrayList(Triple) = .empty;
    defer new_list.deinit(allocator);
    var removed: bool = false;
    for (state.?.installed_targets) |installed| {
        if (installed.equals(triple)) {
            std.debug.assert(!removed);
            const version_path = try allocator.print("{0s}{1c}targets{1c}{2s}", .{
                toolchain_path,
                sep,
                triple_str,
            });
            defer allocator.free(version_path);
            try std.Io.Dir.cwd().deleteTree(io, version_path);
            removed = true;
            continue;
        }
        try new_list.append(allocator, installed);
    }
    if (!removed) {
        std.log.err("Target '{0s}' is not installed and thus cannot be removed", .{triple_str});
        return error.TargetNotPresent;
    }
    const new_list_slice = try new_list.toOwnedSlice(allocator);
    allocator.free(state.?.installed_targets);
    state.?.installed_targets = new_list_slice;

    try save(io, allocator, toolchain_path);
    std.log.info("Removed target '{s}' successfully", .{triple_str});
}

pub fn setActiveToolchain(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    version: []const u8,
) !void {
    _ = try get(io, allocator, arena, toolchain_path);

    for (state.?.toolchain_installed) |installed| {
        if (std.mem.eql(u8, version, installed)) {
            // Everything okay, the version we want to switch to is installed
            break;
        }
    } else {
        std.log.err("Version '{0s}' is not yet installed. Run 'flint install {0s}' first.", .{version});
        return error.VersionNotPresent;
    }

    if (state.?.toolchain_active) |old_active| {
        if (std.mem.eql(u8, old_active, version)) {
            return;
        }
        allocator.free(old_active);
    }
    state.?.toolchain_active = try allocator.dupe(u8, version);

    try save(io, allocator, toolchain_path);
}

pub fn setActiveFip(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    toolchain_path: []const u8,
    language: []const u8,
    version: []const u8,
) !u8 {
    _ = try get(io, allocator, arena, toolchain_path);

    loop: for ((try Registry.get(io, allocator, arena, toolchain_path)).fip) |fip| {
        if (!std.mem.startsWith(u8, version, fip.version)) {
            continue;
        }
        for (fip.modules) |module| {
            if (!std.mem.eql(u8, module.language, language)) {
                continue;
            }
            for (module.releases) |release| {
                if (std.mem.eql(u8, release.version, version)) {
                    // This version does indeed exist for this version, we can continue
                    break :loop;
                }
            }
        }
    } else {
        std.log.err(
            \\Version '{0s}' is not a valid version for the '{1s}' language.
            \\       Run 'flint fip list {1s}' to get a list of all available versions for the '{1s}' language.
        , .{ version, language });
        return 1;
    }

    loop: for (state.?.fip_installed) |installed| {
        if (!std.mem.eql(u8, language, installed.language)) {
            continue;
        }
        for (installed.versions) |ver| {
            if (std.mem.eql(u8, version, ver)) {
                // Everything okay, the version we want to switch to is installed
                break :loop;
            }
        }
    } else {
        std.log.err("Version '{0s}' is not yet installed. Run 'flint fip install {0s}' first.", .{version});
        return 1;
    }

    for (state.?.fip_active) |*active| {
        if (std.mem.eql(u8, active.language, language)) {
            if (std.mem.eql(u8, active.version, version)) {
                return 0;
            }
            allocator.free(active.version);
            active.version = try allocator.dupe(u8, version);
            break;
        }
    } else {
        // This language is not yet part of the active list so we need to add it
        const active = &state.?.fip_active;
        active.* = try allocator.realloc(active.*, active.len + 1);
        active.*[active.len - 1].language = try allocator.dupe(u8, language);
        active.*[active.len - 1].version = try allocator.dupe(u8, version);
    }

    try save(io, allocator, toolchain_path);
    return 0;
}

fn save(io: std.Io, allocator: std.mem.Allocator, toolchain_path: []const u8) !void {
    const state_path: []const u8 = switch (builtin.os.tag) {
        .windows => try allocator.print("{s}\\state.zon", .{toolchain_path}),
        .linux => try allocator.print("{s}/state.zon", .{toolchain_path}),
        else => @panic("Unsupported OS"),
    };
    defer allocator.free(state_path);

    const file: std.Io.File = try std.Io.Dir.cwd().createFile(io, state_path, .{});
    defer file.close(io);
    var file_writer = file.writerStreaming(io, &.{});
    try dump(&file_writer.interface);
    try file_writer.flush();

    // Always delete the active symlink, only re-create it if a toolchain is active
    const sep = std.fs.path.sep;
    const active_toolchain_path = try allocator.print("{0s}{1c}toolchain{1c}active", .{ toolchain_path, sep });
    defer allocator.free(active_toolchain_path);
    if (builtin.os.tag == .windows) {
        std.Io.Dir.cwd().deleteDir(io, active_toolchain_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    } else {
        std.Io.Dir.cwd().deleteFile(io, active_toolchain_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    if (state.?.toolchain_active) |target| {
        const target_path = try allocator.print("{0s}{1c}toolchain{1c}{2s}", .{ toolchain_path, sep, target });
        defer allocator.free(target_path);

        try std.Io.Dir.cwd().symLink(io, target_path, active_toolchain_path, .{ .is_directory = true });
    }

    const active_bundle_path = try allocator.print("{0s}{1c}bundles{1c}active", .{ toolchain_path, sep });
    defer allocator.free(active_bundle_path);
    if (builtin.os.tag == .windows) {
        std.Io.Dir.cwd().deleteDir(io, active_bundle_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    } else {
        std.Io.Dir.cwd().deleteFile(io, active_bundle_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    if (state.?.bundle_active) |target| {
        const target_path = try allocator.print("{0s}{1c}bundles{1c}{2s}", .{ toolchain_path, sep, target });
        defer allocator.free(target_path);

        try std.Io.Dir.cwd().symLink(io, target_path, active_bundle_path, .{ .is_directory = true });
    }

    for (state.?.fip_active) |active| {
        const active_fip_path = try allocator.print("{0s}{1c}fip{1c}{2s}{1c}active", .{ toolchain_path, sep, active.language });
        defer allocator.free(active_fip_path);

        if (builtin.os.tag == .windows) {
            std.Io.Dir.cwd().deleteDir(io, active_fip_path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        } else {
            std.Io.Dir.cwd().deleteFile(io, active_fip_path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }

        const target_fip_path = try allocator.print("{0s}{1c}fip{1c}{2s}{1c}{3s}", .{ toolchain_path, sep, active.language, active.version });
        defer allocator.free(target_fip_path);

        try std.Io.Dir.cwd().symLink(io, target_fip_path, active_fip_path, .{ .is_directory = true });
    }
}
