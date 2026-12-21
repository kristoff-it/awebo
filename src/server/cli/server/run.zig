extern "kernel32" fn SetConsoleCtrlHandler(
    HandlerRoutine: ?*const fn (std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL,
    Add: std.os.windows.BOOL,
) callconv(.winapi) std.os.windows.BOOL;

var shutdown_event_io: Io = undefined;
var shutdown_event: Io.Event = .unset;
fn posixSigintHandler(_: std.posix.SIG) callconv(.c) void {
    std.log.info("received SIGINT", .{});
    shutdown_event.set(shutdown_event_io);
}
fn windowsConsoleCtrlHandler(ctrl_type: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL {
    const CTRL_C_EVENT: std.os.windows.DWORD = 0;
    switch (ctrl_type) {
        CTRL_C_EVENT => {
            shutdown_event.set(shutdown_event_io);
            return .TRUE;
        },
        else => return .FALSE,
    }
}

pub fn run(io: Io, gpa: Allocator, it: *std.process.Args.Iterator) void {
    const cmd: Command = .parse(it);

    std.log.info("starting awebo server", .{});
    defer std.log.info("goodbye", .{});

    // Setup graceful shutdown signal handler
    shutdown_event_io = io;
    switch (builtin.target.os.tag) {
        .linux, .macos => std.posix.sigaction(.INT, &.{
            .handler = .{ .handler = &posixSigintHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        }, null),

        .windows => if (SetConsoleCtrlHandler(&windowsConsoleCtrlHandler, .TRUE).toBool()) {
            std.log.err("unable to setup ctrl+c handler, continuing anyway", .{});
        },

        else => std.log.err(
            "ctrl+c handler for this platform unimplemented, continuing anyway",
            .{},
        ),
    }

    var run_future = io.concurrent(runInner, .{ io, gpa, &cmd }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => std.process.fatal("concurrency unavailable", .{}),
    };
    defer run_future.cancel(io) catch {};

    shutdown_event.wait(io) catch |err| switch (err) {
        error.Canceled => unreachable, // we should not get canceled
    };
}
fn runInner(io: Io, gpa: Allocator, cmd: *const Command) Io.Cancelable!noreturn {
    Server.run(io, gpa, cmd.db_path, cmd.tcp, cmd.udp) catch |err| switch (err) {
        else => |e| return e,
        error.AlreadyReported => std.process.exit(1),
        error.OutOfMemory => std.process.fatal("out of memory", .{}),
        error.ConcurrencyUnavailable => std.process.fatal("concurrency unavailable", .{}),
    };
}

const Command = struct {
    tcp: Io.net.IpAddress,
    udp: Io.net.IpAddress,
    db_path: [:0]const u8,

    fn parse(it: *std.process.Args.Iterator) Command {
        var tcp: ?Io.net.IpAddress = null;
        var udp: ?Io.net.IpAddress = null;
        var db_path: ?[:0]const u8 = null;

        var args: cli.Args = .init(it);

        while (args.peek()) |current_arg| {
            if (args.help()) exitHelp(0);
            if (args.option("tcp")) |tcp_opt| {
                tcp = Io.net.IpAddress.parseLiteral(tcp_opt) catch |err| {
                    cli.fatal(
                        "unable to parse '{s}' as an ip address: {t}",
                        .{ tcp_opt, err },
                    );
                };
            } else if (args.option("udp")) |udp_opt| {
                udp = Io.net.IpAddress.parseLiteral(udp_opt) catch |err| {
                    cli.fatal(
                        "unable to parse '{s}' as an ip address with port: {t}",
                        .{ udp_opt, err },
                    );
                };
            } else if (args.option("db-path")) |db_path_opt| {
                db_path = db_path_opt;
            } else {
                cli.fatal("unknown argument: '{s}'", .{current_arg});
            }
        }

        const default_tcp_addr = comptime Io.net.IpAddress.parse("::", 1991) catch unreachable;
        const default_udp_addr = comptime Io.net.IpAddress.parse("::", 1992) catch unreachable;
        return .{
            .tcp = tcp orelse default_tcp_addr,
            .udp = udp orelse default_udp_addr,
            .db_path = db_path orelse "awebo.db",
        };
    }
};

fn exitHelp(status: u8) noreturn {
    std.debug.print(
        \\Usage: awebo-server server run [OPTIONAL_ARGS]
        \\
        \\Start the Awebo server.
        \\
        \\Optional arguments:
        \\  --db-path DB_PATH    Path to the SQLite database to be used.
        \\                       Defaults to 'awebo.db'.
        \\  --tcp IP:PORT        Address and port for TCP communication.
        \\                       Defaults to '[::]:1991'.
        \\  --udp IP:PORT        Address and port for UDP communication.
        \\                       Defaults to '[::]:1992'.
        \\  --help, -h           Show this menu and exit.
        \\
        \\
    , .{});

    std.process.exit(status);
}

const builtin = @import("builtin");

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const cli = @import("../../../cli.zig");
const Server = @import("../../Server.zig");
