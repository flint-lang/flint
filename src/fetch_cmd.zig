const std = @import("std");
const builtin = @import("builtin");
const clap = @import("clap");

const net = @import("net.zig");
const extract = @import("extract.zig");

const Toml = @import("Toml.zig");

pub fn main(io: std.Io, environ_map: *std.process.Environ.Map, gpa: std.mem.Allocator, arena: std.mem.Allocator) !u8 {
    const toml: Toml = try Toml.get(io, arena, "flint.toml");

    const flint_dir: std.Io.Dir = if (std.Io.Dir.cwd().openDir(io, "flint", .{})) |dir| dir else |_| blk: {
        try std.Io.Dir.cwd().createDir(io, "flint", .default_dir);
        break :blk try std.Io.Dir.cwd().openDir(io, "flint", .{});
    };
    defer flint_dir.close(io);

    try flint_dir.writeFile(io, .{
        .sub_path = ".gitignore",
        .data =
        \\.gitignore
        \\.pkg
        \\.gen
        \\.log
        \\
        ,
    });

    const flint_pkg_cache_path: []const u8 = try getPkgCacheDir(environ_map, gpa);
    defer gpa.free(flint_pkg_cache_path);
    try std.Io.Dir.cwd().createDirPath(io, flint_pkg_cache_path);

    const flint_pkg_dir = if (flint_dir.openDir(io, ".pkg", .{})) |dir| dir else |_| blk: {
        try flint_dir.createDir(io, ".pkg", .default_dir);
        break :blk try flint_dir.openDir(io, ".pkg", .{});
    };
    defer flint_pkg_dir.close(io);

    var flint_pkg_path_buffer: [std.Io.Dir.max_path_bytes]u8 = @splat(0);
    const flint_pkg_path_len = try flint_pkg_dir.realPath(io, &flint_pkg_path_buffer);
    const flint_pkg_path: []const u8 = flint_pkg_path_buffer[0..flint_pkg_path_len];

    for (toml.deps) |dep| {
        switch (dep.src) {
            .none => unreachable,
            .path => |path| if (std.Io.Dir.cwd().openDir(io, path, .{})) |open| open.close(io) else |_| {
                std.log.err("Path '{s}' of dependency '{s}' is not a directory", .{ path, dep.name });
                return 1;
            },
            .link => |link| {
                const full_url: []const u8 = switch (link.tag_or_rev) {
                    .none => unreachable,
                    .tag => |tag| try gpa.print("{s}/archive/refs/tags/{s}.tar.gz", .{ link.url, tag }),
                    .rev => |rev| try gpa.print("{s}/archive/{s}.tar.gz", .{ link.url, rev }),
                };
                defer gpa.free(full_url);

                const url_hash: []const u8 = try net.computeSHA256(gpa, full_url);
                defer gpa.free(url_hash);
                const pkg_file_path: []const u8 = try gpa.print("{s}{c}url-{s}.tar.gz", .{ flint_pkg_cache_path, std.fs.path.sep, url_hash });
                defer gpa.free(pkg_file_path);

                if (std.Io.Dir.cwd().openFile(io, pkg_file_path, .{})) |open| open.close(io) else |_| {
                    std.log.info("Fetching dependency '{s}'...", .{dep.name});
                    try net.downloadFile(io, gpa, full_url, pkg_file_path);
                    try net.checkFileIntegrity(io, gpa, pkg_file_path, link.sha256);
                }

                const pkg_hash: []const u8 = try net.computeFileSHA256(io, gpa, pkg_file_path);
                defer gpa.free(pkg_hash);

                if (link.sha256) |sha256| {
                    if (!std.mem.eql(u8, sha256, pkg_hash)) {
                        std.log.warn("Field '{s}.sha256' malformed\n         Expected: '{s}'\n         But got:  '{s}'", .{ dep.name, pkg_hash, sha256 });
                        return 1;
                    }
                } else {
                    std.log.warn("Field '{s}.sha256' malformed\n         Expected '{s}'", .{ dep.name, pkg_hash });
                    return 1;
                }

                const dep_dir_path: []const u8 = try gpa.print("{s}{c}{s}", .{ flint_pkg_path, std.fs.path.sep, pkg_hash });
                defer gpa.free(dep_dir_path);
                if (std.Io.Dir.cwd().openDir(io, dep_dir_path, .{})) |open| open.close(io) else |_| {
                    try std.Io.Dir.cwd().deleteTree(io, dep_dir_path);
                    try std.Io.Dir.cwd().createDir(io, dep_dir_path, .default_dir);
                    try extract.tarGz(io, gpa, pkg_file_path, dep_dir_path, 1);
                }
            },
        }
    }
    return 0;
}

fn getPkgCacheDir(environ_map: *std.process.Environ.Map, allocator: std.mem.Allocator) ![]const u8 {
    const sep = std.fs.path.sep;
    switch (builtin.os.tag) {
        .linux => {
            if (environ_map.get("XDG_CACHE_HOME")) |xdg_cache| {
                return allocator.print("{0s}{1c}flint{1c}pkg", .{ xdg_cache, sep });
            } else if (environ_map.get("HOME")) |home| {
                return allocator.print("{0s}{1c}.cache{1c}flint{1c}pkg", .{ home, sep });
            } else {
                return error.EnvironMapBrokenOnLinux;
            }
            unreachable;
        },
        .windows => {
            const localappdata = environ_map.get("LOCALAPPDATA") orelse
                return error.LocalAppDataNotSet;
            return allocator.print("{0s}{1c}Flint{1c}cache{1c}pkg", .{ localappdata, sep });
        },
        else => @panic("Unsupported OS"),
    }
    unreachable;
}
