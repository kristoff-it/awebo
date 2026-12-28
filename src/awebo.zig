const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;

const proto = @import("proto.zig");

pub const permissions = @import("awebo/permissions.zig");
pub const Database = @import("awebo/Database.zig");
pub const Invite = @import("awebo/Invite.zig");

/// Like `proto.message.Kind`, but with some additional tags only used locally
/// by the client.
pub const MessageKind = enum(u8) {
    chat = @backingInt(proto.message.Kind.chat),
    system = @backingInt(proto.message.Kind.system),

    /// Client-only. Indicates that messages with uid < this one are missing from the history.
    missing_messages_older,
    /// Client-only. Indicates that messages with uid > this one are missing from the history.
    missing_messages_newer,

    pub fn fromProto(mk: proto.message.Kind) MessageKind {
        return @bitCast(mk);
    }
    pub fn toProto(mk: MessageKind) ?proto.message.Kind {
        return switch (mk) {
            .chat,
            .system,
            => @bitCast(mk),

            .missing_messages_older,
            .missing_messages_newer,
            => null,
        };
    }
};

pub const IdGenerator = struct {
    last: proto.Uid,

    pub fn init(last: proto.Uid) IdGenerator {
        return .{ .last = last };
    }

    pub fn new(g: *IdGenerator, comptime Id: type) Id {
        const id = g.last.next();
        g.last = id;
        return @bitCast(id);
    }
};

// An awebo datetime is the number of seconds from the server epoch.
pub const Date = enum(u32) {
    epoch = 0,
    _,

    pub fn init(ts: Io.Timestamp, server_epoch: i64) Date {
        return @fromBackingInt(@intCast(ts.toSeconds() - server_epoch));
    }

    pub fn now(io: Io, server_epoch: i64) Date {
        const ts = Io.Clock.real.now(io);
        return .init(ts, server_epoch);
    }

    // pub fn toTimestamp(d: Date, server_epoch: i64) Io.Timestamp {
    //     const dd: i64 = @intCast(d);
    //     const unix_seconds = server_epoch + dd;
    //     return .fromNanoseconds(unix_seconds * std.time.ns_per_s);
    // }

    /// To be used in a call to 'print()' with a '{f}' placeholder.
    pub fn fmt(d: Date, tz: *const zeit.TimeZone, server_epoch: i64) Formatter {
        return .{
            .date = d,
            .server_epoch = server_epoch,
            .tz = tz,
        };
    }

    /// For debugging, see Date.fmt() for pretty printing.
    pub fn format(d: Date, w: *Io.Writer) !void {
        try w.print("Date({})", .{@backingInt(d)});
    }

    pub const Formatter = struct {
        server_epoch: i64,
        date: Date,
        tz: *const zeit.TimeZone,
        gofmt: []const u8 = "Jan 2 15:04:05 2006",

        pub fn format(f: Formatter, w: *Io.Writer) !void {
            const instant = zeit.instant(.{
                .unix_timestamp = f.server_epoch + @backingInt(f.date),
            }, f.tz);
            const time = instant.time();
            time.gofmt(w, f.gofmt) catch return error.WriteFailed;
        }
    };

    const zeit = @import("zeit");
};

/// Set of utilities shared between client and server that mostly deal with
/// networking / realtine OS fiddling.
pub const network_utils = struct {
    pub fn setCurrentThreadRealtime(period_ms: usize) void {
        const period_ns: u64 = @as(u64, period_ms) * std.time.ns_per_ms;
        const computation_ns = period_ns * 2 / 10; // estimate: 20% of period needed
        const constraint_ns = period_ns * 3 / 10; // must finish within 30% of period

        switch (builtin.target.os.tag) {
            else => @compileError("TODO: add support for new OS"),
            .linux => for (@as([]const std.os.linux.sched_attr, &.{ .{
                .policy = @bitCast(std.os.linux.SCHED{ .mode = .DEADLINE }),
                .runtime = computation_ns,
                .deadline = constraint_ns,
                .period = period_ns,
            }, .{
                .policy = @bitCast(std.os.linux.SCHED{ .mode = .RR }),
                .priority = 1,
            }, .{
                .policy = @bitCast(std.os.linux.SCHED{ .mode = .NORMAL }),
                .nice = @bitCast(@as(i32, -15)),
            } })) |*attr| {
                const policy = @as(std.os.linux.SCHED, @bitCast(attr.policy)).mode;
                switch (std.os.linux.errno(std.os.linux.sched_setattr(0, attr, 0))) {
                    .SUCCESS => {
                        std.log.info("set realtime policy {t} for network thread", .{policy});
                        break;
                    },
                    else => |err| std.log.err("unable to set realtime policy {t} for the network thread: {t}", .{ policy, err }),
                }
            },
            .windows => {
                std.log.err("TODO: implement thread realtime scheduling for windows", .{});
            },
            .macos => {
                const c = @import("c");

                const thread = c.pthread_self();

                var timebase: c.mach_timebase_info_data_t = undefined;
                if (c.mach_timebase_info(&timebase) != c.KERN_SUCCESS) {
                    std.log.err("unable to read mach timebase", .{});
                    return;
                }

                const ns_to_abs = struct {
                    fn convert(ns: u64, denom: u32, numer: u32) u32 {
                        return @intCast(ns * denom / numer);
                    }
                }.convert;

                var policy = c.thread_time_constraint_policy_data_t{
                    .period = ns_to_abs(period_ns, timebase.denom, timebase.numer),
                    .computation = ns_to_abs(computation_ns, timebase.denom, timebase.numer),
                    .constraint = ns_to_abs(constraint_ns, timebase.denom, timebase.numer),
                    .preemptible = c.TRUE,
                };

                const mach_thread = c.pthread_mach_thread_np(thread);

                const kr = c.thread_policy_set(
                    mach_thread,
                    c.THREAD_TIME_CONSTRAINT_POLICY,
                    @ptrCast(&policy),
                    c.THREAD_TIME_CONSTRAINT_POLICY_COUNT,
                );

                if (kr != c.KERN_SUCCESS) {
                    std.log.err("unable to set realtime policy for the network thread", .{});
                    return;
                }
            },
        }
    }

    pub fn setTcpNoDelay(io: Io, socket: Io.net.Socket) void {
        const yes: c_int = 1;
        setsockopt(
            io,
            socket.handle,
            std.c.IPPROTO.TCP,
            std.c.TCP.NODELAY,
            &std.mem.toBytes(yes),
        ) catch |err| {
            std.log.debug("failed to enable TCP_NODELAY: {t}", .{err});
        };
    }

    pub fn setUdpBufferSize(io: Io, socket: Io.net.Socket) void {
        const size: c_int = 1024 * 1024 * 16;
        switch (builtin.target.os.tag) {
            else => @compileError("TODO: implement support for this OS"),
            .linux => {
                setsockopt(
                    io,
                    socket.handle,
                    std.os.linux.SOL.SOCKET,
                    std.os.linux.SO.RCVBUF,
                    &std.mem.toBytes(size),
                ) catch |err| {
                    std.log.err("unable to set UDP RCVBUF: {t}", .{err});
                };
                setsockopt(
                    io,
                    socket.handle,
                    std.os.linux.SOL.SOCKET,
                    std.os.linux.SO.SNDBUF,
                    &std.mem.toBytes(size),
                ) catch |err| {
                    std.log.err("unable to set UDP SNDBUF: {t}", .{err});
                };
            },
            .macos => {
                setsockopt(
                    io,
                    socket.handle,
                    std.c.SOL.SOCKET,
                    std.c.SO.RCVBUF,
                    &std.mem.toBytes(size),
                ) catch |err| {
                    std.log.err("unable to set UDP RCVBUF: {t}", .{err});
                };
                setsockopt(
                    io,
                    socket.handle,
                    std.c.SOL.SOCKET,
                    std.c.SO.SNDBUF,
                    &std.mem.toBytes(size),
                ) catch |err| {
                    std.log.err("unable to set UDP SNDBUF: {t}", .{err});
                };
            },
            .windows => {
                @compileError("TODO");
            },
        }
    }

    pub fn setUdpDscp(io: Io, socket: Io.net.Socket) void {
        // We use DSCP AF41 (0b100010), specifying high-priority traffic with a low drop precedence.
        //
        // It might be better for our voice data to use DSCP EF (0b101110), which minimizes loss and
        // jitter. However, this is not suitable for video streams, because it can result in very
        // aggressive packet dropping policies being applied for high-bandwidth streams.
        //
        // The two LSBs here are for ECN (congestion notification) and are left zeroed.
        const lvl: c_int = 0b100010_00;
        switch (builtin.target.os.tag) {
            else => @compileError("TODO: implement support for this OS"),
            .linux => {
                setsockopt(
                    io,
                    socket.handle,
                    switch (socket.address) {
                        .ip4 => std.os.linux.IPPROTO.IP,
                        .ip6 => std.os.linux.IPPROTO.IPV6,
                    },
                    switch (socket.address) {
                        .ip4 => std.os.linux.IP.TOS,
                        .ip6 => std.os.linux.IPV6.TCLASS,
                    },
                    &std.mem.toBytes(lvl),
                ) catch |err| {
                    std.log.err("unable to set UDP DSCP: {t}", .{err});
                };
            },
            .macos => {
                setsockopt(
                    io,
                    socket.handle,
                    switch (socket.address) {
                        .ip4 => std.c.IPPROTO.IP,
                        .ip6 => std.c.IPPROTO.IPV6,
                    },
                    switch (socket.address) {
                        .ip4 => 3, //std.c.darwin.IP.TOS,
                        .ip6 => 36, //std.c.darwin.IPV6.TCLASS,
                    },
                    &std.mem.toBytes(lvl),
                ) catch |err| {
                    std.log.err("unable to set UDP DSCP: {t}", .{err});
                };
            },
            .windows => {
                const IPPROTO_IP: c_int = 0;
                const IPPROTO_IPV6: c_int = 41;
                const IP_TOS: c_int = 3;
                const IPV6_TCLASS: c_int = 39;

                setsockopt(
                    io,
                    socket.handle,
                    switch (socket.address) {
                        .ip4 => IPPROTO_IP,
                        .ip6 => IPPROTO_IPV6,
                    },
                    switch (socket.address) {
                        .ip4 => IP_TOS,
                        .ip6 => IPV6_TCLASS,
                    },
                    &std.mem.toBytes(lvl),
                ) catch |err| {
                    std.log.err("unable to set UDP DSCP: {t}", .{err});
                };
            },
        }
    }

    pub const SetSockOptError = error{
        /// The socket is already connected, and a specified option cannot be set while the socket is connected.
        AlreadyConnected,

        /// The option is not supported by the protocol.
        InvalidProtocolOption,

        /// The send and receive timeout values are too big to fit into the timeout fields in the socket structure.
        TimeoutTooBig,

        /// Insufficient resources are available in the system to complete the call.
        SystemResources,

        /// Setting the socket option requires more elevated permissions.
        PermissionDenied,

        OperationUnsupported,
        NetworkDown,
        FileDescriptorNotASocket,
        SocketNotBound,
        NoDevice,

        Unexpected,
    };

    /// Set a socket's options.
    fn setsockopt(io: Io, fd: Io.net.Socket.Handle, level: i32, optname: u32, opt: []const u8) SetSockOptError!void {
        const system = switch (builtin.target.os.tag) {
            else => @compileLog("TODO: implement setsockopt for this target"),
            .macos => std.c,
            .linux => std.os.linux,
            .windows => {
                const sys = struct {
                    const windows = std.os.windows;

                    fn socketOptionAfd(io_: Io, socket: Io.net.Socket.Handle, mode: windows.AFD.SOCKOPT_INFO.Mode, level_: i32, opt_name: u32, opt_val: []u8) !void {
                        const r = (try io_.operate(.{
                            .device_io_control = .{
                                .file = .{ .handle = socket, .flags = .{ .nonblocking = true } },
                                .code = windows.IOCTL.AFD.SOCKOPT,
                                .in = @ptrCast(&windows.AFD.SOCKOPT_INFO{
                                    .mode = mode,
                                    .level = level_,
                                    .optname = opt_name,
                                    .optval = opt_val.ptr,
                                    .optlen = opt_val.len,
                                }),
                            },
                        })).device_io_control;
                        switch (r.u.Status) {
                            .SUCCESS => return,
                            .CANCELLED => unreachable,
                            .INSUFFICIENT_RESOURCES => return error.SystemResources,
                            else => |status| return windows.unexpectedStatus(status),
                        }
                    }

                    const apc_align = Io.Threaded.apc_align;

                    fn flagApc(userdata: ?*anyopaque, _: *windows.IO_STATUS_BLOCK, _: windows.ULONG) align(apc_align) callconv(.winapi) void {
                        const flag: *bool = @ptrCast(userdata);
                        flag.* = true;
                    }
                };

                return sys.socketOptionAfd(io, fd, .set, level, optname, @constCast(opt)) catch |err| switch (err) {
                    error.Canceled => return,
                    else => |e| return e,
                };
            },
        };
        switch (system.errno(system.setsockopt(fd, level, optname, opt.ptr, @intCast(opt.len)))) {
            .SUCCESS => {},
            .BADF => unreachable, // always a race condition
            .NOTSOCK => unreachable, // always a race condition
            .INVAL => unreachable,
            .FAULT => unreachable,
            .DOM => return error.TimeoutTooBig,
            .ISCONN => return error.AlreadyConnected,
            .NOPROTOOPT => return error.InvalidProtocolOption,
            .NOMEM => return error.SystemResources,
            .NOBUFS => return error.SystemResources,
            .PERM => return error.PermissionDenied,
            .NODEV => return error.NoDevice,
            .OPNOTSUPP => return error.OperationUnsupported,
            else => |err| {
                if (builtin.optimize == .debug) {
                    std.debug.print("unexpected errno: {d}\n", .{@backingInt(err)});
                    std.debug.dumpCurrentStackTrace(.{});
                }
                return error.Unexpected;
            },
        }
    }
};

test {
    _ = Database;
}
