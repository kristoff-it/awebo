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

pub fn runHostManager(
    core: *Core,
    host_id: Host.Id,
) Io.Cancelable!noreturn {
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    const address_str: []const u8 = address: {
        var locked = try Core.lockStateCancelable(core);
        defer locked.unlock();
        break :address core.getHost(host_id).?.address;
    };

    while (true) {
        try core.putEvent(.{ .host_update = .{
            .host_id = host_id,
            .new_status = .attempting,
        } });

        const address: Io.net.IpAddress, const stream: Io.net.Stream = connectHost(io, address_str, 1991, .{
            .mode = .stream,
            .protocol = .tcp,
            // TODO: re-enable when implemented in Zig
            // .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .real } },
        }) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| {
                log.debug("tcp connect failed: {t}", .{e});
                try core.putEvent(.{ .host_update = .{
                    .host_id = host_id,
                    .new_status = .{ .failed = .{
                        .reason = switch (e) {
                            error.InvalidSocketAddress => .bad_address,
                            error.UnknownHostName => .unknown_host,
                            else => .network,
                        },
                        .retry_at = core.now() + 2 * std.time.ns_per_s,
                    } },
                } });
                try io.sleep(.fromSeconds(2), .real);
                continue;
            },
        };
        defer stream.close(io);

        awebo.network_utils.setTcpNoDelay(io, stream.socket);

        log.debug("connected to host", .{});

        var read_buf: [4096]u8 = undefined;
        var tcp_reader = stream.reader(io, &read_buf);

        var write_buf: [4096]u8 = undefined;
        var tcp_writer = stream.writer(io, &write_buf);

        var write_queue_buf: [256][]const u8 = undefined;

        var hc: HostConnection = .{
            .address = address,
            .stream = stream,
            .write_queue = .init(&write_queue_buf),
        };

        runHostManagerFallible(
            core,
            host_id,
            &hc,
            &tcp_reader.interface,
            &tcp_writer.interface,
        ) catch |err| switch (err) {
            error.Canceled => |e| return e,

            error.OutOfMemory => std.process.fatal("out of memory", .{}),
            error.ConcurrencyUnavailable => std.process.fatal("concurrency unavaliable", .{}),

            error.WriteFailed => switch (tcp_writer.err.?) {
                error.Canceled => |e| return e,
                else => |e| {
                    log.debug("tcp write failed: {t}", .{e});
                    try core.putEvent(.{ .host_update = .{
                        .host_id = host_id,
                        .new_status = .{ .failed = .{
                            .reason = .network,
                            .retry_at = core.now() + 2 * std.time.ns_per_s,
                        } },
                    } });
                    try io.sleep(.fromSeconds(2), .awake);
                    continue;
                },
            },

            error.ReadFailed => switch (tcp_reader.err.?) {
                error.Canceled => |e| return e,
                else => |e| {
                    log.debug("tcp read failed: {t}", .{e});
                    try core.putEvent(.{ .host_update = .{
                        .host_id = host_id,
                        .new_status = .{ .failed = .{
                            .reason = .network,
                            .retry_at = core.now() + 2 * std.time.ns_per_s,
                        } },
                    } });
                    try io.sleep(.fromSeconds(2), .awake);
                    continue;
                },
            },

            error.AweboProtocol,
            error.SliceTooBig,
            error.InvalidPacket,
            => |e| {
                log.debug("protocol error: {t}", .{e});
                try core.putEvent(.{ .host_update = .{
                    .host_id = host_id,
                    .new_status = .{ .failed = .{
                        .reason = .protocol,
                        .retry_at = core.now() + 2 * std.time.ns_per_s,
                    } },
                } });
                try io.sleep(.fromSeconds(2), .awake);
                continue;
            },

            error.AuthenticationFailed => {
                log.debug("authentication failure", .{});
                try core.putEvent(.{ .host_update = .{
                    .host_id = host_id,
                    .new_status = .{ .failed = .{
                        .reason = .auth,
                        .retry_at = core.now() + 2 * std.time.ns_per_s,
                    } },
                } });
                try io.sleep(.fromSeconds(2), .awake);
                continue;
            },
        };
    }
}

const HostManagerError = Io.Cancelable || Io.ConcurrentError || Allocator.Error || error{
    ReadFailed,
    WriteFailed,
    AweboProtocol,
    SliceTooBig,
    InvalidPacket,
    AuthenticationFailed,
};

fn runHostManagerFallible(
    core: *Core,
    host_id: Host.Id,
    hc: *HostConnection,
    reader: *Io.Reader,
    writer: *Io.Writer,
) HostManagerError!noreturn {
    const gpa = core.gpa;
    const io = core.io;

    log.debug("connected", .{});

    const max_uid: proto.Uid, const username: []const u8, const password: []const u8 = details: {
        var locked = try Core.lockStateCancelable(core);
        defer locked.unlock();
        const host = core.getHost(host_id).?;
        break :details .{ host.max_uid, host.username, host.password };
    };

    try proto.client.Packet.write(.{ .authenticate = .{
        .max_uid = max_uid,
        .device_kind = .pc,
        .method = .{ .login = .{
            .username = username,
            .password = password,
        } },
    } }, writer);
    try writer.flush();

    log.debug("sent auth request", .{});

    const client_id: proto.client.Id = client_id: {
        var response_arena: std.heap.ArenaAllocator = .init(gpa);
        defer response_arena.deinit();
        const response: proto.server.Packet = try .read(response_arena.allocator(), reader);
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

    const Select = Io.Select(union(enum) {
        send_recv: HostManagerError!noreturn,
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
            .client_id = client_id,
            .synced = false,
        } },
    } });

    try select.concurrent(.send_recv, runHostReceive, .{ core, host_id, hc, reader });
    try select.concurrent(.send_recv, runHostSend, .{ core, hc, writer });

    switch (try select.await()) {
        .send_recv => |result| try result,
    }
}

fn runHostReceive(
    core: *Core,
    host_id: Host.Id,
    hc: *HostConnection,
    reader: *Io.Reader,
) HostManagerError!noreturn {
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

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
                hc.write_queue.putOne(io, pong_slice) catch |err| switch (err) {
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
    writer: *Io.Writer,
) HostManagerError!noreturn {
    const gpa = core.gpa;
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    while (true) {
        log.debug("waiting for messages", .{});
        var messages_buf: [64][]const u8 = undefined;
        const messages_len = hc.write_queue.get(io, &messages_buf, 1) catch |err| switch (err) {
            error.Closed => unreachable, // we never close this queue
            else => |e| return e,
        };
        const messages = messages_buf[0..messages_len];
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

/// There should be only one of these tasks active at a time
pub fn runHostMediaManager(
    core: *Core,
    server_tcp_addr: Io.net.IpAddress,
    client_id: proto.client.Id,
    nonce: u64,
) void {
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    const server_addr: Io.net.IpAddress = addr: {
        var addr = server_tcp_addr;
        addr.setPort(1992);
        break :addr addr;
    };

    const addr: Io.net.IpAddress = switch (server_addr) {
        .ip4 => .{ .ip4 = .unspecified(0) },
        .ip6 => .{ .ip6 = .unspecified(0) },
    };

    const sock: Io.net.Socket = addr.bind(io, .{ .mode = .dgram, .protocol = .udp }) catch |err| {
        std.process.fatal("unable to bind socket: {t}", .{err});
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
    sock.send(io, &server_addr, &open_path) catch return;

    select.concurrent(.receive, runHostMediaReceiver, .{ core, sock, &server_addr }) catch return;
    select.concurrent(.send, runHostMediaSender, .{ core, sock, &server_addr }) catch return;

    _ = select.await() catch return;
}

fn runHostMediaReceiver(
    core: *Core,
    sock: Io.net.Socket,
    server_addr: *const Io.net.IpAddress,
) !void {
    const gpa = core.gpa;
    const io = core.io;

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exited", .{@src().fn_name});

    const dbuf = try gpa.alloc(u8, 64 * 1280);
    defer gpa.free(dbuf);

    while (true) {
        const m = try sock.receive(io, dbuf);
        if (!m.from.eql(server_addr)) continue;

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
    server_addr: *const Io.net.IpAddress,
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
        const target_bitrate: u32 = 10_000_000; // 10 Mbps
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
                batch_buf[batch_len] = .{ .address = server_addr, .data_ptr = p.ptr, .data_len = p.len };
                batch_len += 1;
                continue;
            }

            assert(core.audio.capture_packets.beginReadAdditionalChunk() == null); // all audio packets fit in one chunk

            if (core.webcam_capture.vc.packets.beginReadMainChunk()) |p| {
                batch_buf[batch_len] = .{ .address = server_addr, .data_ptr = p.ptr, .data_len = p.len };
                batch_len += 1;
                continue;
            }

            if (core.screen_capture.vc.packets.beginReadMainChunk()) |p| {
                batch_buf[batch_len] = .{ .address = server_addr, .data_ptr = p.ptr, .data_len = p.len };
                batch_len += 1;
                continue;
            }

            if (core.webcam_capture.vc.packets.beginReadAdditionalChunk()) |p| {
                batch_buf[batch_len] = .{ .address = server_addr, .data_ptr = p.ptr, .data_len = p.len };
                batch_len += 1;
                continue;
            }

            if (core.screen_capture.vc.packets.beginReadAdditionalChunk()) |p| {
                batch_buf[batch_len] = .{ .address = server_addr, .data_ptr = p.ptr, .data_len = p.len };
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
    address: Io.net.IpAddress,
    stream: Io.net.Stream,
    write_queue: Io.Queue([]const u8),
};

fn connectHost(
    io: Io,
    sock_addr_str: []const u8,
    default_port: u16,
    connect_options: Io.net.IpAddress.ConnectOptions,
) (error{InvalidSocketAddress} || Io.net.HostName.ConnectError)!struct { Io.net.IpAddress, Io.net.Stream } {
    if (Io.net.IpAddress.parseLiteral(sock_addr_str)) |addr_parsed| {
        var addr = addr_parsed;
        if (addr.getPort() == 0) addr.setPort(default_port);
        const stream = try addr.connect(io, connect_options);
        return .{ addr, stream };
    } else |err| switch (err) {
        error.InvalidAddress, error.InvalidPort => {},
    }

    const hostname_str: []const u8, const port: u16 = host_port: {
        const hostname_str, const port_str = std.mem.cutScalarLast(u8, sock_addr_str, ':') orelse {
            break :host_port .{ sock_addr_str, default_port };
        };
        const port: u16 = std.fmt.parseInt(u16, port_str, 10) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return error.InvalidSocketAddress,
        };
        break :host_port .{ hostname_str, port };
    };

    const hostname = Io.net.HostName.init(hostname_str) catch |err| switch (err) {
        error.NameTooLong, error.InvalidHostName => return error.InvalidSocketAddress,
    };
    return hostNameConnect(hostname, io, port, connect_options);
}
// The following functions are copied from `std.Io.net.HostName` and modified slightly to return the
// `Io.net.IpAddress` corresponding to the successfully-connected `Io.net.Stream`.
fn hostNameConnect(
    host_name: Io.net.HostName,
    io: Io,
    port: u16,
    options: Io.net.IpAddress.ConnectOptions,
) Io.net.HostName.ConnectError!struct { Io.net.IpAddress, Io.net.Stream } {
    var connect_many_buffer: [32]struct { Io.net.IpAddress, Io.net.IpAddress.ConnectError!Io.net.Stream } = undefined;
    var connect_many_queue: Io.Queue(struct { Io.net.IpAddress, Io.net.IpAddress.ConnectError!Io.net.Stream }) = .init(&connect_many_buffer);

    var connect_many = io.async(connectMany, .{ host_name, io, port, &connect_many_queue, options });
    defer {
        connect_many.cancel(io) catch {};
        while (connect_many_queue.getOneUncancelable(io)) |loser| {
            if (loser[1]) |s| s.close(io) else |_| {}
        } else |err| switch (err) {
            error.Closed => {},
        }
    }

    var ip_connect_error: ?Io.net.IpAddress.ConnectError = null;

    while (connect_many_queue.getOne(io)) |addr_and_result| {
        const address, const result = addr_and_result;
        if (result) |stream| {
            return .{ address, stream };
        } else |err| switch (err) {
            error.Canceled => unreachable,

            error.SystemResources,
            error.OptionUnsupported,
            error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded,
            => |e| return e,

            error.WouldBlock => return error.Unexpected,

            else => |e| ip_connect_error = e,
        }
    } else |err| switch (err) {
        error.Canceled => |e| return e,
        error.Closed => {
            // There was no successful connection attempt. If there was a lookup error, return that.
            try connect_many.await(io);
            // Otherwise, return the error from a failed IP connection attempt.
            return ip_connect_error orelse
                return error.UnknownHostName;
        },
    }
}
fn connectMany(
    host_name: Io.net.HostName,
    io: Io,
    port: u16,
    results: *Io.Queue(struct { Io.net.IpAddress, Io.net.IpAddress.ConnectError!Io.net.Stream }),
    options: Io.net.IpAddress.ConnectOptions,
) Io.net.HostName.LookupError!void {
    defer results.close(io);

    var lookup_buffer: [32]Io.net.HostName.LookupResult = undefined;
    var lookup_queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&lookup_buffer);
    var lookup_future = io.async(Io.net.HostName.lookup, .{ host_name, io, &lookup_queue, .{
        .port = port,
        .canonical_name_buffer = null,
    } });
    defer lookup_future.cancel(io) catch {};

    var group: Io.Group = .init;
    defer group.cancel(io);

    while (lookup_queue.getOne(io)) |dns_result| switch (dns_result) {
        .address => |address| group.async(io, enqueueConnection, .{ address, io, results, options }),
        .canonical_name => continue,
    } else |err| switch (err) {
        error.Canceled => |e| return e,
        error.Closed => {
            try group.await(io);
            return lookup_future.await(io);
        },
    }
}
fn enqueueConnection(
    address: Io.net.IpAddress,
    io: Io,
    queue: *Io.Queue(struct { Io.net.IpAddress, Io.net.IpAddress.ConnectError!Io.net.Stream }),
    options: Io.net.IpAddress.ConnectOptions,
) Io.Cancelable!void {
    const result = address.connect(io, options) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| e, // other errors go in the result queue
    };
    errdefer if (result) |s| s.close(io) else |_| {};
    queue.putOne(io, .{ address, result }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.Closed => unreachable, // `queue` must not be closed
    };
}
