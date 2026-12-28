const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const folders = @import("folders");
const Host = @import("../Host.zig");
const Core = @import("../Core.zig");
const options = @import("options");

const log = std.log.scoped(.persistence);

var cfg_dir: ?std.Io.Dir = null;
var cache_dir: ?std.Io.Dir = null;

pub fn load(core: *Core) Allocator.Error!void {
    const io = core.io;
    const arena = core.arena;

    const cfg_path = if (options.local_cache) ".awebo-config" else try std.fs.path.join(arena, &.{
        folders.getPath(io, arena, core.environ, .local_configuration) catch @panic("oom") orelse blk: {
            log.err("known-folders failed to find the local config dir, defaulting to '.config/'", .{});
            break :blk ".config/";
        },
        "awebo",
    });

    log.debug("config path: '{s}'", .{cfg_path});

    const dir = std.Io.Dir.cwd().createDirPathOpen(io, cfg_path, .{
        .open_options = .{ .iterate = true },
    }) catch |err| {
        log.err("could not open the system's local configuration dir, reverting to using defaults: {s}", .{
            @errorName(err),
        });

        // dvui.toast(@src(), .{
        //     .message =
        //     \\Failed to open the local config directory.
        //     \\Reverting to default settings.
        //     ,
        //     .window = &client.window,
        // }) catch {
        //     log.err("failed to show dvui toast", .{});
        // };

        return;
    };
    cfg_dir = dir;

    var dir_it = dir.iterateAssumeFirstIteration();
    while (dir_it.next(io) catch @panic("unexpected")) |entry| {
        switch (entry.kind) {
            else => continue,
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".awebo")) continue;
                const value = dir.readFileAlloc(io, entry.name, arena, .limited(1024 * 1024)) catch |err| {
                    log.debug("error accessing cfg file '{s}', ignoring: {s}", .{
                        entry.name, @errorName(err),
                    });
                    continue;
                };

                const key = try arena.dupe(u8, entry.name[0 .. entry.name.len - ".awebo".len]);
                try core.cfg.putNoClobber(core.gpa, key, value);
            },
        }
    }

    const cache_path = if (options.local_cache) ".awebo-cache" else try std.fs.path.join(arena, &.{
        folders.getPath(io, arena, core.environ, .cache) catch @panic("oom") orelse blk: {
            log.err("known-folders failed to find the local cache dir, defaulting to '.cache/'", .{});
            break :blk ".cache/";
        },
        "awebo",
    });

    core.cache_path = cache_path;

    log.debug("cache path: '{s}'", .{cache_path});

    const cache = std.Io.Dir.cwd().createDirPathOpen(io, cache_path, .{
        .open_options = .{ .iterate = true },
    }) catch |err| {
        log.err("could not open the system's cache dir: {s}", .{
            @errorName(err),
        });

        // dvui.toast(@src(), .{
        //     .message =
        //     \\Failed to open the local cache directory.
        //     ,
        //     .window = &client.window,
        // }) catch {
        //     log.err("failed to show dvui toast", .{});
        // };

        return;
    };
    cache_dir = cache;

    const hosts_val = core.cfg.get("hosts") orelse return;
    var it = std.mem.tokenizeScalar(u8, hosts_val, '\n');
    var idx: u32 = 1;
    blk: while (it.next()) |address| : (idx += 1) {
        const username = it.next() orelse {
            log.debug("missing username field from host file, abandoning", .{});
            break :blk;
        };
        const password = it.next() orelse {
            log.debug("missing password field from host file, abandoning", .{});
            break :blk;
        };

        _ = core.addHost(.{
            .initial_connection = false,
            .address = address,
            .username = username,
            .password = password,
        }) catch |err| switch (err) {
            // We never write duplicate data into the file, but
            // in case a user did this to themselves by editing the file
            // manually, we can be graceful about it, I guess.
            error.DuplicateHost => continue,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    for (core.hosts.items) |*host| {
        try host.loadFromDatabase(core.gpa);
    }
}

pub fn updateHosts(io: Io, hosts: []const Host) Io.Cancelable!void {
    log.debug("updating hosts...", .{});
    const dir = cfg_dir orelse {
        log.debug("no cfg path, giving up", .{});
        return;
    };

    var af = dir.createFileAtomic(io, "hosts.awebo", .{ .replace = true }) catch |err| {
        log.warn("failed to create hosts.awebo: {t}", .{err});
        return;
    };
    defer af.deinit(io);

    var bufw: [4096]u8 = undefined;
    var writer_state = af.file.writer(io, &bufw);
    const w = &writer_state.interface;
    for (hosts) |h| {
        if (h.initial_connection) {
            // This host shouldn't be persisted to the configuration file yet. Once the initial
            // connection succeeds, this flag will be cleared and `updateHosts` will be called again
            // to write out the updated configuration.
            continue;
        }
        w.print("{s}\n{s}\n{s}\n", .{ h.address, h.username, h.password }) catch |err| switch (err) {
            error.WriteFailed => switch (writer_state.err.?) {
                error.Canceled => |e| return e,
                else => {
                    log.warn("failed to write hosts.awebo: {t}", .{err});
                    return;
                },
            },
        };
    }
    w.flush() catch |err| switch (err) {
        error.WriteFailed => switch (writer_state.err.?) {
            error.Canceled => |e| return e,
            else => {
                log.warn("failed to write hosts.awebo: {t}", .{err});
                return;
            },
        },
    };
    af.replace(io) catch |err| {
        log.info("failed to update atomically hosts.awebo: {s}", .{
            @errorName(err),
        });
        return;
    };

    log.debug("updated hosts.awebo", .{});
}

/// Returned slice is allocated into `gpa` and owned by the caller.
pub fn hostDatabasePath(
    gpa: Allocator,
    cache_dir_path: []const u8,
    address: []const u8,
) Allocator.Error![:0]u8 {
    const path = try std.fmt.allocPrintSentinel(
        gpa,
        "{s}{c}{s}.db",
        .{ cache_dir_path, std.fs.path.sep, address },
        0,
    );
    errdefer comptime unreachable;

    // In the address in that string, replace some special characters with underscores.
    const addr_part = path[path.len - address.len - 3 .. path.len - 3];
    std.debug.assert(std.mem.eql(u8, addr_part, address));
    std.mem.replaceScalar(u8, addr_part, ':', '_');
    std.mem.replaceScalar(u8, addr_part, '/', '_');
    std.mem.replaceScalar(u8, addr_part, '\\', '_');

    return path;
}
