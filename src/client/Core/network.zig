const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const awebo = @import("../../awebo.zig");
const proto = @import("../../proto.zig");
const opus = @import("../media/Audio/opus.zig");
const persistence = @import("../Core/persistence.zig");
const Core = @import("../Core.zig");
const Host = @import("../Host.zig");
const log = std.log.scoped(.net);

pub const debug = if (builtin.mode != .debug) void else struct {
    pub var drop_next_media_packets: std.atomic.Value(usize) = .init(0);
    var remaining_packets_to_drop: usize = 0;
    // var dred_decoder: *opus.DredDecoder = undefined;
    // var dred_state: *opus.DredState = undefined;
};

pub const HostConnectMode = union(enum) {
    join: *Core.ui.FirstConnectionStatus,
    connect: struct {
        host_id: Host.Id,
        max_uid: proto.Uid,
    },
};

pub fn runHostManager(
    core: *Core,
    mode: HostConnectMode,
    address: []const u8,
    username: []const u8,
    password: []const u8,
) error{Canceled}!void {
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    // On return this fuction must have progressed `fcs` to a terminal state.
    defer if (builtin.mode == .debug) switch (mode) {
        .join => |fcs| assert(fcs.isDone()),
        .connect => {},
    };

    const addr = Io.net.IpAddress.parse(address, 1991) catch unreachable; // already validated
    var hc: HostConnection = .{
        .address = address,
        .username = username,
        .password = password,
        .tcp = .{
            .addr = addr,
            .stream = undefined,
        },
    };

    var retry_count: usize = 0;
    while (true) : (retry_count += 1) {
        if (retry_count > 0) {
            if (mode == .connect) core.putEvent(.{ .host_update = .{
                .host_id = mode.connect.host_id,
                .new_status = .{ .failed = core.now() + (2 * std.time.ns_per_s) },
            } }) catch return;
            log.debug("disconnected, sleeping", .{});
            io.sleep(.fromSeconds(2), .real) catch return;
        }

        if (mode == .connect) core.putEvent(.{ .host_update = .{
            .host_id = mode.connect.host_id,
            .new_status = .attempting,
        } }) catch return;

        hc.tcp.stream = addr.connect(io, .{
            .mode = .stream,
            .protocol = .tcp,
            // TODO: re-enable when implemented in Zig
            // .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .real } },
        }) catch |err| switch (err) {
            error.Canceled => return,
            else => continue,
        };

        awebo.network_utils.setTcpNoDelay(io, hc.tcp.stream.socket);

        if (retry_count > 0) {
            log.debug("reconnected", .{});
        }

        defer hc.tcp.stream.close(io);

        hc.tcp.queue = .init(&hc.tcp.qbuf);
        hc.tcp.reader_state = hc.tcp.stream.reader(io, &hc.tcp.rbuf);
        hc.tcp.writer_state = hc.tcp.stream.writer(io, &hc.tcp.wbuf);

        runHostManagerFallible(core, mode, &hc) catch |err| switch (err) {
            // error.SystemResources,
            // error.ProcessFdQuotaExceeded,
            // error.UnsupportedClock,
            error.OutOfMemory,
            => oom(), // noreturn
            // error.Timeout,
            error.WriteFailed,
            error.ReadFailed,
            error.InvalidPacket,
            error.SliceTooBig,
            // error.ConnectionResetByPeer,
            // error.WouldBlock,
            // error.AccessDenied,
            // error.Unexpected,
            // error.AddressUnavailable,
            // error.NetworkDown,
            // error.AddressFamilyUnsupported,
            // error.ProtocolUnsupportedBySystem,
            // error.ProtocolUnsupportedByAddressFamily,
            // error.SocketModeUnsupported,
            // error.OptionUnsupported,
            // error.ConnectionPending,
            // error.ConnectionRefused,
            // error.HostUnreachable,
            // error.NetworkUnreachable,
            => {
                log.debug("network error: {t}", .{err});
                switch (mode) {
                    .join => |fcs| fcs.update(core, @src(), .network_error),
                    .connect => {},
                }
                return;
            },
            error.Closed => {
                log.debug("channel closed", .{});
                switch (mode) {
                    .join => |fcs| fcs.update(core, @src(), .canceled),
                    .connect => {},
                }
                return;
            },
            error.Canceled => {
                log.debug("canceled", .{});
                switch (mode) {
                    .join => |fcs| fcs.update(core, @src(), .canceled),
                    .connect => {},
                }
                return error.Canceled;
            },
            error.AweboProtocol => {
                log.debug("protocol error", .{});
                switch (mode) {
                    .join => |fcs| fcs.update(core, @src(), .network_error),
                    .connect => {},
                }
                return;
            },
            error.AuthenticationFailed => {
                log.debug("authentication failure", .{});
                switch (mode) {
                    .join => |fcs| fcs.update(core, @src(), .authentication_failure),
                    .connect => {},
                }
                return;
            },
            error.DuplicateHost => {
                log.debug("duplicate host", .{});
                switch (mode) {
                    .join => |fcs| fcs.update(core, @src(), .duplicate),
                    .connect => {},
                }
                return;
            },
            error.ConcurrencyUnavailable => fatal("concurrency unavaliable", .{}),
        };
    }
}

fn runHostManagerFallible(
    core: *Core,
    mode: HostConnectMode,
    hc: *HostConnection,
) !void {
    const gpa = core.gpa;
    const io = core.io;

    log.debug("connected", .{});
    switch (mode) {
        .join => |fcs| fcs.update(core, @src(), .connected),
        .connect => {},
    }

    const address = hc.address;
    const username = hc.username;
    const password = hc.password;
    const w = &hc.tcp.writer_state.interface;
    const r = &hc.tcp.reader_state.interface;

    try proto.client.Packet.write(.{ .authenticate = .{
        .max_uid = switch (mode) {
            .join => .min,
            .connect => |c| c.max_uid,
        },
        .device_kind = .pc,
        .method = .{ .login = .{
            .username = username,
            .password = password,
        } },
    } }, w);
    try w.flush();

    log.debug("sent auth request", .{});

    const client_id: proto.client.Id = client_id: {
        var response_arena: std.heap.ArenaAllocator = .init(gpa);
        defer response_arena.deinit();
        const response: proto.server.Packet = try .read(response_arena.allocator(), r);
        switch (response) {
            .authenticate_reply => |auth_reply| switch (auth_reply.result) {
                .authorized => |client_id| break :client_id client_id,
                else => return error.AuthenticationFailed,
            },
            else => |_, response_tag| {
                log.debug("expected 'authenticate_reply' packet, got '{t}'", .{response_tag});
                return error.AweboProtocol;
            },
        }
    };
    log.debug("authenticated successfully", .{});

    switch (mode) {
        .join => |fcs| fcs.update(core, @src(), .authenticated),
        .connect => {},
    }

    const host_id = switch (mode) {
        .connect => |c| host_id: {
            var locked = try core.lockStateCancelable();
            defer locked.unlock();
            if (core.getHost(c.host_id)) |host| {
                host.updateSelfUserId(client_id.user_id);
            }
            break :host_id c.host_id;
        },
        .join => |fcs| blk: {
            const host_id = host: {
                const db_path = try std.fmt.allocPrintSentinel(gpa, "{f}.db", .{
                    std.fs.path.fmtJoin(&.{ core.cache_path, address }),
                }, 0);
                defer gpa.free(db_path);
                std.mem.replaceScalar(u8, db_path, ':', '_');
                var locked = try core.lockStateCancelable();
                defer locked.unlock();
                const host = try core.addHost(.{
                    .address = address,
                    .username = username,
                    .password = password,
                    .db = .{ .create = .{
                        .path = db_path,
                        .user_id = client_id.user_id,
                    } },
                });
                try persistence.updateHosts(core.io, core.hosts.items);
                break :host host;
            };

            log.debug("host added successfully", .{});
            fcs.update(core, @src(), .success);
            break :blk host_id;
        },
    };

    const Select = Io.Select(union(enum) {
        receive: @typeInfo(@TypeOf(runHostReceive)).@"fn".return_type.?,
        send: @typeInfo(@TypeOf(runHostSend)).@"fn".return_type.?,
    });
    var buf: [2]Select.Union = undefined;
    var select: Select = .init(io, &buf);
    defer select.cancelDiscard();

    // Must happen before starting the `runHostReceive` task, so that the host is marked as
    // connected before the core attempts to handle any of its network packets.
    log.debug("notifying core we connected successfully", .{});
    try core.putEvent(.{ .host_update = .{
        .host_id = host_id,
        .new_status = .{ .active = .{
            .conn = hc,
            .client_slot = client_id.slot,
            .synced = false,
        } },
    } });

    try select.concurrent(.receive, runHostReceive, .{ core, hc, host_id });
    try select.concurrent(.send, runHostSend, .{ core, hc });

    _ = try select.await();

    //hc.tcp.manager_future =

}

fn runHostReceive(
    core: *Core,
    hc: *HostConnection,
    host_id: Host.Id,
) !void {
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    const reader = &hc.tcp.reader_state.interface;
    while (true) {
        // This block ensures that the `defer` saves the new packet arena state *before* we submit
        // the `.net_packet` event to `core`. Otherwise, `core` could make the arena available for
        // reuse before we've actually updated it.
        const packet: proto.server.Packet = packet: {
            log.debug("waiting for available packet buffer", .{});
            const arena_state_ptr = try core.nextPacketBuffer();
            log.debug("waiting to receive packet", .{});

            var packet_arena = arena_state_ptr.promote(core.gpa);
            defer arena_state_ptr.* = packet_arena.state;

            _ = packet_arena.reset(.{ .retain_with_limit = 1_000_000 });

            break :packet try .read(packet_arena.allocator(), reader);
        };
        log.debug("received '{t}' packet", .{packet});
        switch (packet) {
            .authenticate_reply, .invite_info_reply => {
                // These should not occur after authentication.
                return error.InvalidPacket;
            },
            .ping => |ping| {
                defer core.net_packet_buffers.available.post(io); // we're going to process this packet immediately
                log.debug("received ping (nonce={d}), returning pong", .{ping.nonce});
                // Just send the pong immediately instead of going through `Core`.
                var aw: Io.Writer.Allocating = .init(core.gpa);
                defer aw.deinit();
                proto.client.Packet.write(.{ .pong = .{
                    .nonce = ping.nonce,
                } }, &aw.writer) catch |err| switch (err) {
                    error.WriteFailed => return error.OutOfMemory,
                    error.SliceTooBig => unreachable, // no slices in this packet
                };
                const pong_slice = try aw.toOwnedSlice();
                errdefer core.gpa.free(pong_slice);
                log.debug("queueing {d} bytes to send to server", .{pong_slice.len});
                hc.tcp.queue.putOne(io, pong_slice) catch |err| switch (err) {
                    error.Closed => unreachable, // we never close this queue
                    else => |e| return e,
                };
            },
            else => try core.putEvent(.{ .net_packet = .{
                .host_id = host_id,
                .packet = packet,
            } }),
        }
    }
}

fn runHostSend(
    core: *Core,
    hc: *HostConnection,
) !void {
    const gpa = core.gpa;
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    const writer = &hc.tcp.writer_state.interface;
    while (true) {
        var msgbuf: [64][]const u8 = undefined;
        log.debug("waiting for messages", .{});
        const messages = msgbuf[0..try hc.tcp.queue.get(io, &msgbuf, 1)];
        {
            var n_bytes: u64 = 0;
            for (messages) |msg| n_bytes += msg.len;
            log.debug("sending {d} messages ({d} bytes) to server", .{ messages.len, n_bytes });
        }
        try writer.writeVecAll(messages);
        for (messages) |msg| gpa.free(msg);
        try writer.flush();
    }
}

const udp_video_framing = @sizeOf(proto.media.Header) + @sizeOf(proto.media.Video);

// There should be only one of these tasks active at a time
pub fn runHostMediaManager(
    core: *Core,
    hc: *HostConnection,
    client_id: proto.client.Id,
    nonce: u64,
) void {
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    const server = Io.net.IpAddress.parse(hc.address, 1992) catch unreachable;

    const addr: Io.net.IpAddress = switch (server) {
        .ip4 => .{ .ip4 = .unspecified(0) },
        .ip6 => .{ .ip6 = .unspecified(0) },
    };

    const sock: Io.net.Socket = addr.bind(io, .{ .mode = .dgram, .protocol = .udp }) catch |err| {
        std.process.fatal("unable to bing socket: {t}", .{err});
    };
    defer if (builtin.target.os.tag != .windows) sock.close(io);

    // set dscp to bump up priority of our packets.
    awebo.network_utils.setUdpDscp(io, sock);
    awebo.network_utils.setUdpBufferSize(io, sock);

    const Select = Io.Select(union(enum) {
        receive: @typeInfo(@TypeOf(runHostMediaReceiver)).@"fn".return_type.?,
        send: @typeInfo(@TypeOf(runHostMediaSender)).@"fn".return_type.?,
    });
    var sbuf: [2]Select.Union = undefined;
    var select: Select = .init(io, &sbuf);
    defer select.cancelDiscard();

    // Temporary code because Io cancelation on windows is not implemented
    // yet in Zig. By closing the socket early we unblock the media
    // receiver. Maybe also cause UB. Oh well.
    // When deleting make sure to remove the OS check a few lines above.
    defer if (builtin.target.os.tag == .windows) sock.close(io);

    const open_path = proto.media.OpenPath.serialize(client_id, nonce);
    sock.send(io, &server, &open_path) catch return;

    select.concurrent(.receive, runHostMediaReceiver, .{ core, sock, &server }) catch return;
    select.concurrent(.send, runHostMediaSender, .{ core, sock, &server }) catch return;

    _ = select.await() catch return;
}

fn runHostMediaReceiver(
    core: *Core,
    sock: Io.net.Socket,
    server: *const Io.net.IpAddress,
) !void {
    const gpa = core.gpa;
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    const dbuf = gpa.alloc(u8, 64 * 1280) catch oom();
    defer gpa.free(dbuf);

    while (true) {
        const m = try sock.receive(io, dbuf);
        if (!m.from.eql(server)) continue;

        const header, const body = proto.media.Header.parse(m.data) orelse continue;
        const cid = header.stream_id.client_id;
        {
            var locked = try Core.lockStateCancelable(core);
            defer locked.unlock();

            if (debug != void) {
                const update = debug.drop_next_media_packets.swap(0, .acq_rel);

                if (update > 0) {
                    debug.remaining_packets_to_drop = update;
                }

                if (debug.remaining_packets_to_drop > 0) {
                    debug.remaining_packets_to_drop -= 1;
                    log.debug("<<DROPPING MEDIA PACKET {}>>", .{debug.remaining_packets_to_drop});
                    continue;
                }
            }

            const active_call = switch (core.active_call) {
                .none, .connecting => {
                    log.debug("media receiver no active call, ignoring", .{});
                    continue;
                },
                .connected => |*active_call| active_call,
            };

            switch (header.stream_id.kind) {
                .voice => {
                    const audio_stream = active_call.voice_streams.get(cid) orelse {
                        continue; // stream no longer active
                    };
                    const voice, const data = proto.media.Voice.parse(body) orelse continue;
                    audio_stream.packets.writePacket(io, voice.restart, header.sequence, data);

                    if (opus.packetHasLbrr(data) catch false) {
                        try core.putEvent(.{ .caller_speaking = .{
                            .time_ns = core.now(),
                            .caller = cid,
                        } });
                    }
                },
                .camera => {
                    const video_stream = active_call.video_streams.get(.{
                        .client_id = cid,
                        .kind = .camera,
                    }) orelse {
                        continue; // stream no longer active
                    };
                    video_stream.pushChunk(header.sequence, body);
                },
                .screen => {
                    const video_stream = active_call.video_streams.get(.{
                        .client_id = cid,
                        .kind = .screen,
                    }) orelse {
                        continue; // stream no longer active
                    };
                    video_stream.pushChunk(header.sequence, body);
                },
                else => @panic("TODO: implement support for other streams!"),
            }
        }
    }
}

fn runHostMediaSender(
    core: *Core,
    sock: Io.net.Socket,
    server: *const Io.net.IpAddress,
) !void {
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    awebo.network_utils.setCurrentThreadRealtime(20);

    if (debug != void) {
        // debug.dred_decoder = try .create();
        // debug.dred_state = try .create();
    }

    const max_bytes_per_message: u32 = 1280;

    const message_interval: Io.Duration = .fromNanoseconds(interval_ns: {
        const target_bitrate: u32 = 16_000_000; // 16 Mbps
        const messages_per_second = target_bitrate / (8 * max_bytes_per_message);
        break :interval_ns 1_000_000_000 / messages_per_second;
    });

    var next_send_timestamp: Io.Timestamp = .now(io, .awake);

    while (true) {
        defer core.audio.capture_packets.commitAllReads();
        defer core.webcam_capture.vc.packets.commitAllReads();
        defer core.screen_capture.vc.packets.commitAllReads();

        var batch_buf: [32]Io.net.OutgoingMessage = undefined;
        var batch_len: usize = 0;

        while (batch_len < batch_buf.len) {
            if (core.audio.capture_packets.beginReadMainChunk()) |p| {
                _, const data = proto.media.Voice.parse(p[@sizeOf(proto.media.Header)..]).?;
                if (opus.packetHasLbrr(data) catch false) {
                    try core.putEvent(.{ .caller_speaking = .{
                        .time_ns = core.now(),
                        .caller = null,
                    } });
                }
                batch_buf[batch_len] = .{ .address = server, .data_ptr = p.ptr, .data_len = p.len };
                batch_len += 1;
                continue;
            }

            assert(core.audio.capture_packets.beginReadAdditionalChunk() == null); // all audio packets fit in one chunk

            if (core.webcam_capture.vc.packets.beginReadMainChunk()) |p| {
                batch_buf[batch_len] = .{ .address = server, .data_ptr = p.ptr, .data_len = p.len };
                batch_len += 1;
                continue;
            }

            if (core.screen_capture.vc.packets.beginReadMainChunk()) |p| {
                batch_buf[batch_len] = .{ .address = server, .data_ptr = p.ptr, .data_len = p.len };
                batch_len += 1;
                continue;
            }

            if (core.webcam_capture.vc.packets.beginReadAdditionalChunk()) |p| {
                batch_buf[batch_len] = .{ .address = server, .data_ptr = p.ptr, .data_len = p.len };
                batch_len += 1;
                continue;
            }

            if (core.screen_capture.vc.packets.beginReadAdditionalChunk()) |p| {
                batch_buf[batch_len] = .{ .address = server, .data_ptr = p.ptr, .data_len = p.len };
                batch_len += 1;
                continue;
            }

            break;
        }

        if (batch_len > 0) {
            try Io.Timeout.sleep(.{ .deadline = next_send_timestamp.withClock(.awake) }, io);
            const maybe_err, const num_sent = sock.sendManyTimeout(io, batch_buf[0..batch_len], .{}, .none);
            if (maybe_err) |err| switch (err) {
                error.Canceled => |e| return e,
                else => {
                    log.err("sendMany failed: {t}", .{err});
                    return;
                },
            };
            assert(num_sent == batch_len);
            next_send_timestamp = Io.Timestamp.now(io, .awake).addDuration(
                .fromNanoseconds(message_interval.toNanoseconds() * batch_len),
            );
        } else {
            // Nothing to send, wait for a packet
            try core.outgoing_media_packet_ready.wait(io);
            core.outgoing_media_packet_ready.reset();
        }
    }
}

pub const HostConnection = struct {
    address: []const u8,
    username: []const u8,
    password: []const u8,
    tcp: struct {
        addr: Io.net.IpAddress,
        stream: Io.net.Stream,

        qbuf: [256][]const u8 = undefined,
        queue: Io.Queue([]const u8) = undefined,

        rbuf: [4096]u8 = undefined,
        reader_state: Io.net.Stream.Reader = undefined,

        wbuf: [4096]u8 = undefined,
        writer_state: Io.net.Stream.Writer = undefined,

        manager_future: Io.Future(void) = undefined,
    },
    udp: ?struct {
        addr: Io.net.IpAddress,
        sock: Io.net.Socket,
        read_buf: [1472]u8 = undefined,
    } = null,
};

fn oom() noreturn {
    fatal("oom", .{});
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt, args);
    if (builtin.mode == .debug) @breakpoint();
    std.process.exit(1);
}
