const builtin = @import("builtin");
const options = @import("options");
const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Settings = @import("../../Settings.zig");
const RateLimiter = @import("../../RateLimiter.zig");
const awebo = @import("../../../awebo.zig");
const proto = @import("../../../proto.zig");
const Database = awebo.Database;
const Query = Database.Query;
const Host = awebo.Host;
const cli = @import("../../../cli.zig");

const server_log = std.log.scoped(.server);

var shutdown_event_io: Io = undefined;
var shutdown_event: Io.Event = .unset;
pub fn run(io: Io, gpa: Allocator, it: *std.process.Args.Iterator) void {
    const cmd: Command = .parse(it);

    server_log.info("starting awebo server", .{});
    defer server_log.info("goodbye", .{});

    // Setup graceful shutdown signal handler
    shutdown_event_io = io;
    switch (builtin.target.os.tag) {
        .linux, .macos => {
            const posix = std.posix;
            const act: posix.Sigaction = .{
                .handler = .{
                    .handler = struct {
                        fn handler(_: posix.SIG) callconv(.c) void {
                            server_log.info("received SIGINT", .{});
                            shutdown_event.set(shutdown_event_io);
                        }
                    }.handler,
                },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.INT, &act, null);
        },
        .windows => {
            const win = std.os.windows;
            const Impl = struct {
                const HANDLER_ROUTINE = *const fn (
                    dwCtrlType: std.os.windows.DWORD,
                ) callconv(.winapi) std.os.windows.BOOL;

                extern "kernel32" fn SetConsoleCtrlHandler(
                    HandlerRoutine: ?HANDLER_ROUTINE,
                    Add: std.os.windows.BOOL,
                ) callconv(.winapi) std.os.windows.BOOL;

                fn handler(crtl_type: win.DWORD) callconv(.winapi) win.BOOL {
                    const CTRL_C_EVENT: std.os.windows.DWORD = 0;
                    switch (crtl_type) {
                        CTRL_C_EVENT => {
                            shutdown_event.set(shutdown_event_io);
                            return .TRUE;
                        },
                        else => return .FALSE,
                    }
                }
            };

            if (Impl.SetConsoleCtrlHandler(&Impl.handler, .TRUE).toBool()) {
                server_log.err("unable to setup ctrl+c handler, continuing anyway", .{});
            }
        },
        else => server_log.err(
            "ctrl+c handler for this platform was not implemented, " ++
                "consider adding support for it. continuing anyway.",
            .{},
        ),
    }

    if (options.slow) server_log.warn("slow mode enabled", .{});

    server_log.info("loading database", .{});
    db = .init(cmd.db_path, .read_write);
    defer if (builtin.mode == .debug) db.close();
    qs = db.initQueries(Queries);
    cqs = db.initQueries(Database.CommonQueries);
    defer if (builtin.mode == .debug) {
        db.deinitQueries(Queries, &qs);
        db.deinitQueries(Database.CommonQueries, &cqs);
    };
    ___state.init(io, gpa) catch |err| {
        cli.fatal("unable to load state from database: {t}", .{err});
    };
    defer ___state.deinit(gpa);

    server_log.info("server epoch: {d}, last id generated: {}", .{
        ___state.settings.epoch,
        ___state.id.last,
    });

    server_log.info("starting tcp interface at {f}", .{cmd.tcp});
    var tcp = cmd.tcp.listen(io, .{ .reuse_address = true }) catch |err| {
        cli.fatal("unable to listen to '{f}': {t}", .{ cmd.tcp, err });
    };
    defer tcp.deinit(io);
    awebo.network_utils.setTcpNoDelay(io, tcp.socket);

    var tcp_future = io.concurrent(runTcpAccept, .{ io, gpa, tcp }) catch |err| fatalIo(err);
    defer {
        server_log.info("shutting down tcp interface", .{});
        tcp_future.cancel(io) catch {};
    }

    server_log.info("starting udp interface at {f}", .{cmd.udp});
    const udp = cmd.udp.bind(io, .{ .mode = .dgram, .protocol = .udp }) catch |err| {
        cli.fatal("unable to bind '{f}': {t}", .{ cmd.tcp, err });
    };
    defer udp.close(io);

    // set dscp to bump up priority of our packets.
    awebo.network_utils.setUdpDscp(io, udp);
    awebo.network_utils.setUdpBufferSize(io, udp);

    // We will sometimes receive UDP datagrams faster than we can broadcast them back out (assuming
    // we're doing appropriate flow control). To ensure we *process* incoming packets ASAP (which
    // also helps to avoid cases where a burst of incoming packets fills up our kernel UDP buffer),
    // we split UDP into two concurrent tasks: one receiving packets and one sending them. The first
    // task receives a packet, validates it, and if it decides that the packet should be broadcast
    // to a room, pushes it to a queue of "pending" packets. The second task pops a pending packet
    // and forwards it to all recipients, with appropriate flow control to ensure that the server
    // neither sends packets faster than *it* can handle nor sends packets to individual clients
    // faster than *they* can handle.
    const udp_buf_len = 64;

    var udp_pending_packets_buf: [udp_buf_len]PendingUdpPacket = undefined;
    var udp_pending_packets: Io.Queue(PendingUdpPacket) = .init(&udp_pending_packets_buf);

    // To avoid complex memory management and a lot of gpa usage, we pre-allocate buffers for the
    // packets, and pass them back from the UDP "send" thread to the UDP "receive" thread for reuse
    // after a packet has been broadcast.
    var udp_available_buffers_buf: [udp_buf_len]*[1280]u8 = undefined;
    var udp_available_buffers: Io.Queue(*[1280]u8) = .init(&udp_available_buffers_buf);

    const combined_udp_buffers = gpa.alloc([1280]u8, udp_buf_len) catch |err| switch (err) {
        error.OutOfMemory => oom(),
    };
    defer gpa.free(combined_udp_buffers);
    // No, this isn't just `putAll`: we're pushing a *pointer* to each element of the slice.
    for (combined_udp_buffers) |*buf| udp_available_buffers.putOne(io, buf) catch |err| switch (err) {
        error.Canceled => return, // TODO
        error.Closed => unreachable,
    };

    var udp_receive_future = io.concurrent(runUdpReceive, .{
        io,
        gpa,
        udp,
        &udp_pending_packets,
        &udp_available_buffers,
    }) catch |err| fatalIo(err);
    defer udp_receive_future.cancel(io) catch {};

    var udp_send_future = io.concurrent(runUdpSend, .{
        io,
        udp,
        &udp_pending_packets,
        &udp_available_buffers,
    }) catch |err| fatalIo(err);
    defer udp_send_future.cancel(io) catch {};

    server_log.info("server started, send SIGINT (ctrl+c) to shutdown", .{});
    defer server_log.info("begin graceful shutdown", .{});
    shutdown_event.waitUncancelable(io);
}

/// Only canceled on a graceful shutdown by run
fn runTcpAccept(io: Io, gpa: Allocator, tcp: Io.net.Server) !void {
    var g: Io.Group = .init;
    defer g.cancel(io);

    var rl_map: std.AutoArrayHashMapUnmanaged(Io.net.IpAddress, RateLimiter) = .empty;
    defer rl_map.deinit(gpa);

    var tcp_copy = tcp;
    while (true) {
        const stream = try tcp_copy.accept(io);
        server_log.debug("new connnection from {f}", .{stream.socket.address});

        const gop = try rl_map.getOrPut(gpa, stream.socket.address);
        if (!gop.found_existing) gop.value_ptr.* = .init(io, .connect);

        gop.value_ptr.takeToken(io, .connect) catch {
            server_log.err("[fail2ban] {f} reconnection attempt exceeded rate limit", .{stream.socket.address});
            continue;
        };

        g.concurrent(io, runClientManager, .{ io, gpa, stream }) catch {
            stream.close(io);
        };
    }
}

/// Spawns runClientReceive and runClientSend for a TCP connection.
/// Failure in either child coroutine will trigger cancelation of all,
/// ending with the TCP connection getting closed.
fn runClientManager(io: Io, gpa: Allocator, stream: Io.net.Stream) Io.Cancelable!void {
    server_log.debug("{s} starting", .{@src().fn_name});
    defer {
        server_log.debug("{s} exiting", .{@src().fn_name});
        stream.close(io);
    }

    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var qbuf: [64][]const u8 = undefined;
    var client: Client = .{
        .tcp = .{
            .connected_at = tcpId(io),
            .stream = stream,
            .reader_state = stream.reader(io, &rbuf),
            .writer_state = stream.writer(io, &wbuf),
            .queue = .init(&qbuf),
        },
    };
    defer {
        const locked = lockState(io);
        defer locked.unlock(io);
        const state = locked.state;
        client.deinit(io, gpa, state);
    }

    const log = client.scopedLog();
    const reader = &client.tcp.reader_state.interface;

    // Authentication, client won't be able to send any other kind of command
    // until successfully authenticated.
    {
        var auth_arena: std.heap.ArenaAllocator = .init(gpa);
        defer auth_arena.deinit();
        // TODO: timeout
        const packet = proto.client.Packet.read(auth_arena.allocator(), reader) catch |err| switch (err) {
            error.ReadFailed => switch (client.tcp.reader_state.err.?) {
                error.Canceled => |e| return e,
                else => |e| {
                    log.err("tcp connection failed: {t}", .{e});
                    return;
                },
            },
            error.InvalidPacket => {
                log.err("unauthenticated client sent invalid packet", .{});
                return;
            },
            error.OutOfMemory => oom(),
        };
        const authenticate: *const proto.client.Authenticate = switch (packet) {
            .authenticate => |*authenticate| authenticate,
            else => |_, packet_tag| {
                // TODO: failing auth should consume rate limiter tokens
                log.debug("unauthenticated client sent '{t}' packet", .{packet_tag});
                return;
            },
        };
        client.authenticateRequest(io, gpa, authenticate) catch |err| {
            // TODO: failing auth should consume rate limiter tokens
            log.err("error processing Authenticate: {t}", .{err});
            return;
        };
    }

    const Select = Io.Select(union(enum) {
        receive: @typeInfo(@TypeOf(runClientTcpRead)).@"fn".return_type.?,
        send: @typeInfo(@TypeOf(runClientTcpWrite)).@"fn".return_type.?,
    });

    var buf: [2]Select.Union = undefined;
    var select: Select = .init(io, &buf);
    defer select.cancelDiscard();

    select.concurrent(.receive, runClientTcpRead, .{ io, gpa, &client }) catch {
        log.err("TODO fix this error handling code", .{});
        return;
    };
    select.concurrent(.send, runClientTcpWrite, .{ io, gpa, &client }) catch {
        log.err("TODO fix this error handling code", .{});
        return;
    };

    _ = try select.await();
}

/// Runs in a per-connection coroutine after successful authentication.
fn runClientTcpRead(io: Io, gpa: Allocator, client: *Client) !void {
    const log = client.scopedLog();

    var packet_arena: std.heap.ArenaAllocator = .init(gpa);
    defer packet_arena.deinit();

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exiting", .{@src().fn_name});

    assert(client.authenticated != null);

    var rl: RateLimiter = .init(io, .tcp_message);

    const reader = &client.tcp.reader_state.interface;
    while (true) {
        _ = packet_arena.reset(.{ .retain_with_limit = 1_000_000 });

        // Wait for a packet to start
        _ = reader.peekByte() catch |err| switch (err) {
            error.ReadFailed => return client.tcp.reader_state.err.?,
            error.EndOfStream => return,
        };
        log.debug("begin client request", .{});

        rl.takeToken(io, .tcp_message) catch |err| switch (err) {
            error.RateLimit => {
                // TODO: getting booted because of too many messages should
                //       consume runTcpAccept rate limiter tokens
                log.debug("connection exceeded rate limit, closing", .{});
                return error.RateLimit;
            },
        };

        const packet = proto.client.Packet.read(packet_arena.allocator(), reader) catch |err| switch (err) {
            error.ReadFailed => return client.tcp.reader_state.err.?,
            error.InvalidPacket => {
                log.err("client send invalid packet, closing connection", .{});
                return error.BadRequest;
            },
            else => |e| return e,
        };

        const packet_result = switch (packet) {
            .authenticate => {
                // TODO: this should consume runTcpAccept tokens
                log.debug("authenticated client attempted to authenticate again", .{});
                return error.AweboProtocolError;
            },
            .call_join => |*cj| client.callJoinRequest(io, gpa, cj),
            .call_update => |*cu| client.callUpdateRequest(io, gpa, cu),
            .call_share_begin => |*csb| client.callShareBeginRequest(io, gpa, csb),
            .call_share_watch => |*csw| client.callShareWatchRequest(io, gpa, csw),
            .call_share_end => |*cse| client.callShareEndRequest(io, gpa, cse),
            .call_leave => client.callLeaveRequest(io, gpa),
            .chat_typing_notify => |*ctn| client.chatTypingNotifyRequest(io, gpa, ctn),
            .chat_message_send => |*cms| client.chatMessageSendRequest(io, gpa, cms),
            .chat_history_get => |*chg| client.chatHistoryGet(io, gpa, chg),
            .channel_create => |*cc| client.channelCreate(io, gpa, cc),
            .search_messages => |*sm| client.searchMessages(io, gpa, sm),
            .sign_up => @panic("TODO"),
            .invite_info => @panic("TODO"),
        };
        packet_result catch |err| {
            log.err("error processing {t} packet: {t}", .{ packet, err });
        };
    }
}

fn runClientTcpWrite(io: Io, gpa: Allocator, client: *Client) !void {
    const log = client.scopedLog();

    log.debug("{s} started", .{@src().fn_name});
    defer log.debug("{s} exiting", .{@src().fn_name});

    assert(client.authenticated != null);

    const writer = &client.tcp.writer_state.interface;
    while (true) {
        var msgbuf: [64][]const u8 = undefined;
        const messages = msgbuf[0..try client.tcp.queue.get(io, &msgbuf, 1)];
        defer {
            for (messages) |msg| gpa.free(msg);
        }
        log.debug("tcp write got {} messages to send", .{messages.len});
        if (options.slow) {
            for (messages) |m| {
                try io.sleep(.fromSeconds(1), .real);
                try writer.writeAll(m.bytes);
                try writer.flush();
            }
        } else {
            try writer.writeVecAll(messages);
            try writer.flush();
        }
    }
}

const PendingUdpPacket = struct {
    buf: *[1280]u8,
    len: usize,
    dest: Destination,

    const Destination = struct {
        room: proto.channel.Id,
        exclude: ?proto.client.Id,
        only_watching: ?proto.media.StreamId,
    };
};

fn runUdpReceive(
    io: Io,
    gpa: Allocator,
    udp: Io.net.Socket,
    pending_packets: *Io.Queue(PendingUdpPacket),
    available_buffers: *Io.Queue(*[1280]u8),
) !void {
    server_log.debug("{s} started", .{@src().fn_name});
    defer server_log.debug("{s} exiting", .{@src().fn_name});

    awebo.network_utils.setCurrentThreadRealtime(20);

    while (true) {
        if (@hasDecl(Io.net.Socket, "receiveMany")) {
            @compileLog("please upgrade me");
        }

        const buf = try available_buffers.getOne(io);

        const packet = udp.receive(io, buf) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => {
                server_log.debug("udp socket error: '{t}'", .{err});
                return;
            },
        };

        if (try processUdpPacket(io, gpa, &packet)) |forward_dest| {
            try pending_packets.putOne(io, .{
                .buf = buf,
                .len = packet.data.len,
                .dest = forward_dest,
            });
        } else {
            try available_buffers.putOne(io, buf);
        }
    }
}
fn processUdpPacket(
    io: Io,
    gpa: Allocator,
    packet: *const Io.net.IncomingMessage,
) !?PendingUdpPacket.Destination {
    if (packet.flags.trunc or packet.flags.errqueue) {
        server_log.debug("dropping bad udp packet: {any}", .{packet.flags});
        return null;
    }

    var header, const body = proto.media.Header.parse(packet.data) orelse {
        server_log.debug("not enough bytes to parse Header, ignoring", .{});
        return null;
    };

    var locked = lockState(io);
    defer locked.unlock(io);
    const state = locked.state;

    // OpenStream packet
    if (header.sequence == 0) {
        if (@backingInt(header.stream_id.kind) != 0) {
            server_log.debug("dropping bad open stream packet", .{});
            return null;
        }

        const os = proto.media.OpenPath.parse(body) orelse {
            server_log.debug("bad OpenStream packet, ignoring", .{});
            return null;
        };

        server_log.debug("new udp client: {f} {any}", .{ packet.from, os });

        const client = state.clients.tcp_index.get(header.stream_id.client_id) orelse {
            server_log.debug("could not find matching TCP connection, ignoring", .{});
            return null;
        };

        const v = client.voice orelse {
            server_log.debug("TCP client did not request a UDP session, ignoring", .{});
            return null;
        };

        if (v.nonce != os.nonce) {
            server_log.debug("bad nonce, ignoring", .{});
            return null;
        }

        if (client.udp != null) {
            _ = state.removeUdp(io, gpa, client);
        }

        state.setUdp(gpa, client, packet.from);

        server_log.debug("CU JOIN = {}", .{client.authenticated.?});

        state.tcpBroadcast(io, gpa, &.{.{ .callers_update = .{
            .id = client.authenticated.?,
            .action = .{ .join = .{
                .voice = client.voice.?.id,
                .muted = false,
                .muted_server = false,
                .deafened = false,
            } },
        } }});

        return null;
    }

    // Media packet
    const sender = state.clients.udp_index.get(packet.from) orelse {
        server_log.debug("received media udp packet from unknown source: {f}", .{packet.from});

        var it = state.clients.udp_index.iterator();
        while (it.next()) |entry| {
            server_log.debug("[{f}] = {f}", .{ entry.key_ptr.*, entry.value_ptr.*.authenticated.? });
        }
        return null;
    };

    // Make sure the client doesn't spoof the sender id
    // sender.udp.?.last_msg_ms = state.id.new(u64);
    header.stream_id.client_id = sender.authenticated.?;
    proto.media.write.packedStruct(proto.media.Header, packet.data.ptr, header);

    if ((header.sequence >> 31) > 0) {
        server_log.debug("client sent a sequence id > maxint/2, disconnecting", .{});
        sender.deinit(io, gpa, state);
        return null;
    }

    const room = state.clients.voice_index.get(sender.voice.?.id).?;
    switch (header.stream_id.kind) {
        else => unreachable,
        .voice => {
            const voice, _ = proto.media.Voice.parse(body) orelse return null;
            server_log.debug("Voice({f} seq: {} restart: {})", .{
                header.stream_id.client_id,
                header.sequence,
                voice.restart,
            });
        },
        .screen => {
            const sender_state = room.get(sender).?;
            if (sender_state.share.screen == null) {
                server_log.debug(
                    "client without screen sharing session is sending media packets, ignoring",
                    .{},
                );
                return null;
            }

            const screen, _ = proto.media.Video.parse(body) orelse return null;
            server_log.debug("Screen({f} seq: {} chunk: [{}/{}]{s})", .{
                header.stream_id.client_id,
                header.sequence,
                screen.chunk_id,
                screen.total_chunks,
                if (screen.keyframe) "k" else "",
            });
        },
        .camera => {
            const sender_state = room.get(sender).?;
            if (sender_state.share.camera == null) {
                server_log.debug(
                    "client without camera sharing session is sending media packets, ignoring",
                    .{},
                );
                return null;
            }

            const camera, _ = proto.media.Video.parse(body) orelse return null;
            server_log.debug("Camera({f} seq: {} chunk: [{}/{}]{s})", .{
                header.stream_id.client_id,
                header.sequence,
                camera.chunk_id,
                camera.total_chunks,
                if (camera.keyframe) "k" else "",
            });
        },
    }

    // Propagate the packet to anyone watching the stream.
    return .{
        .room = sender.voice.?.id,
        .exclude = switch (options.echo) {
            true => null,
            false => sender.authenticated.?,
        },
        .only_watching = switch (header.stream_id.kind) {
            .voice => null,
            .camera, .screen, .reserved => header.stream_id,
        },
    };
}

fn runUdpSend(
    io: Io,
    udp: Io.net.Socket,
    pending_packets: *Io.Queue(PendingUdpPacket),
    available_buffers: *Io.Queue(*[1280]u8),
) !void {
    // We wait this interval not between every datagram we send, but each broadcast. In other words,
    // we wait the same amount of time after broadcasting a datagram to 1 client as we do after
    // broadcasting it to 10. This means that each *client* sees datagrams at a capped bitrate, but
    // the server is assumed to be able to send packets faster than this.
    const client_message_interval: Io.Duration = .fromNanoseconds(interval_ns: {
        const max_bytes_per_message: u32 = 1280;
        const target_bitrate: u32 = 50_000_000; // 50 Mbps
        const messages_per_second = target_bitrate / (8 * max_bytes_per_message);
        break :interval_ns 1_000_000_000 / messages_per_second;
    });

    // That said, there is also a cap on how fast we (the server) can send datagrams overall---if we
    // didn't cap that we'd be dropping packets all over the place when a room got busy. But the
    // server targets a much higher bandwidth.
    const server_message_interval: Io.Duration = .fromNanoseconds(interval_ns: {
        const max_bytes_per_message: u32 = 1280;
        const target_bitrate: u32 = 700_000_000; // 700 Mbps
        const messages_per_second = target_bitrate / (8 * max_bytes_per_message);
        break :interval_ns 1_000_000_000 / messages_per_second;
    });

    var next_send_timestamp: Io.Timestamp = .now(io, .awake);

    while (true) {
        try Io.Timeout.sleep(.{ .deadline = next_send_timestamp.withClock(.awake) }, io);
        const pending = try pending_packets.getOne(io);
        const after_client_interval: Io.Timestamp = .addDuration(
            .now(io, .awake),
            client_message_interval,
        );
        const after_server_interval = try broadcastUdpPacket(
            io,
            udp,
            pending.dest,
            pending.buf[0..pending.len],
            server_message_interval,
        );
        try available_buffers.putOne(io, pending.buf);
        next_send_timestamp = .fromNanoseconds(@max(
            after_client_interval.toNanoseconds(),
            after_server_interval.toNanoseconds(),
        ));
    }
}
fn broadcastUdpPacket(
    io: Io,
    udp: Io.net.Socket,
    packet_dest: PendingUdpPacket.Destination,
    packet_data: []const u8,
    server_message_interval: Io.Duration,
) !Io.Timestamp {
    var locked = lockState(io);
    defer locked.unlock(io);
    const state = locked.state;

    var next_send_timestamp: Io.Timestamp = .now(io, .awake);

    const room = state.clients.voice_index.get(packet_dest.room).?;

    // We copy the destination addresses because the `OutgoingMessage`s contain a pointer to them
    // and we don't want to be holding the state lock if we're just waiting to send a batch.
    var batch_addrs: [32]Io.net.IpAddress = undefined;
    var batch_buf: [32]Io.net.OutgoingMessage = undefined;
    var batch_len: usize = 0;
    for (room.keys(), room.values()) |client, caller_state| {
        const receiver_udp = &(client.udp orelse {
            server_log.debug("client {} has no udp yet, skipping", .{client.authenticated.?});
            continue;
        });

        if (packet_dest.only_watching) |stream_id| {
            if (!caller_state.watching.contains(stream_id)) continue;
        }

        if (packet_dest.exclude) |exclude_client_id| {
            if (client.authenticated.? == exclude_client_id) {
                server_log.debug("same user, skipping", .{});
                continue;
            }
        }

        batch_addrs[batch_len] = receiver_udp.addr;
        batch_buf[batch_len] = .{
            .address = &batch_addrs[batch_len],
            .data_ptr = packet_data.ptr,
            .data_len = packet_data.len,
        };
        batch_len += 1;

        if (batch_len == batch_buf.len) {
            locked.unlock(io);
            defer locked = lockState(io);
            try Io.Timeout.sleep(.{ .deadline = next_send_timestamp.withClock(.awake) }, io);
            udp.sendMany(io, batch_buf[0..batch_len], .{}) catch |err| {
                server_log.err(
                    "sendMany encountered error {t} while sending {} packets",
                    .{ err, batch_len },
                );
            };
            next_send_timestamp = .addDuration(.now(io, .awake), .fromNanoseconds(
                server_message_interval.toNanoseconds() * batch_len,
            ));
            batch_len = 0;
        }
    }

    if (batch_len > 0) {
        locked.unlock(io);
        defer locked = lockState(io);
        try Io.Timeout.sleep(.{ .deadline = next_send_timestamp.withClock(.awake) }, io);
        udp.sendMany(io, batch_buf[0..batch_len], .{}) catch |err| {
            server_log.err(
                "sendMany encountered error {t} while sending {} packets",
                .{ err, batch_len },
            );
        };
        next_send_timestamp = .addDuration(.now(io, .awake), .fromNanoseconds(
            server_message_interval.toNanoseconds() * batch_len,
        ));
        batch_len = 0;
    }

    return next_send_timestamp;
}

const Client = struct {
    tcp: struct {
        connected_at: i96,
        stream: Io.net.Stream,
        reader_state: Io.net.Stream.Reader = undefined,
        writer_state: Io.net.Stream.Writer = undefined,
        /// Queue of messages to be sent to the client
        queue: Io.Queue([]const u8),
    },

    authenticated: ?proto.client.Id = null,
    voice: ?struct {
        id: proto.channel.Id,
        nonce: u64,
    } = null,

    udp: ?struct {
        addr: Io.net.IpAddress,
        last_msg_ms: u64,
    } = null,

    next: ?*Client = null,
    prev: ?*Client = null,

    pub const Id = u64;

    fn queueTcpPackets(client: *Client, io: Io, gpa: Allocator, packets: []const proto.server.Packet) Io.Cancelable!void {
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (packets) |*packet| {
            packet.write(&aw.writer) catch |err| switch (err) {
                error.WriteFailed => oom(),
                error.SliceTooBig => @panic("tried to serialize invalid packet"),
            };
        }

        const tcp_bytes = aw.toOwnedSlice() catch |err| switch (err) {
            error.OutOfMemory => oom(),
        };
        client.tcp.queue.putOne(io, tcp_bytes) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Closed => unreachable, // we never close this queue
        };
    }

    /// Clean up all references to this client and deinit it
    fn deinit(client: *Client, io: Io, gpa: Allocator, state: *State) void {
        // remove from tcp linked list
        {
            if (client.next) |next| {
                next.prev = client.prev;
            }

            if (client.prev) |prev| {
                prev.next = client.next;
            } else state.clients.head = client.next;
        }

        // remove from tcp index
        _ = state.clients.tcp_index.remove(client.authenticated orelse return);

        // remove from callers
        _ = state.removeFromCall(io, gpa, client);

        // free unsent messages
        // for (0..client.tcp.queue.capacity()) |_| {
        //     // TODO: queue should exprose its front and back slices
        //     gpa.free(client.tcp.queue.getOneUncancelable(io));
        // }
    }

    fn authenticateRequest(client: *Client, io: Io, gpa: Allocator, cmd: *const proto.client.Authenticate) !void {
        const log = client.scopedLog();

        const locked = lockState(io);
        defer locked.unlock(io);
        const state = locked.state;

        const user = getUserByLogin(io, gpa, cmd.method.login.username, cmd.method.login.password) catch |err| switch (err) {
            error.NotFound, error.Password => {
                log.debug("failed auth attempt for user '{s}': {t}", .{ cmd.method.login.username, err });
                const w = &client.tcp.writer_state.interface;
                try proto.server.Packet.write(.{ .authenticate_reply = .{
                    .protocol_version = 1,
                    .result = .{ .unauthorized = .{ .code = .invalid_credentials } },
                } }, w);
                try w.flush();
                return error.Authentication;
            },
        };

        log.debug("checking auth permissions for user", .{});
        const can_auth = serverPermission(&user, .authenticate);
        if (!can_auth) {
            log.debug("no auth permission for user '{s}'", .{cmd.method.login.username});
            const w = &client.tcp.writer_state.interface;
            try proto.server.Packet.write(.{ .authenticate_reply = .{
                .protocol_version = 1,
                .result = .{ .unauthorized = .{ .code = .banned_user } },
            } }, w);
            try w.flush();
            return error.Authentication;
        }

        try state.host.users.set(gpa, user);

        log.debug("client authenticated successfully as '{s}'", .{user.handle});
        const client_id: proto.client.Id = .{
            .user_id = user.id,
            .slot = @fromBackingInt(0), // Temporary hack
        };

        client.authenticated = client_id;

        if (state.clients.head) |old_head| {
            client.next = old_head;
            old_head.prev = client;
        }

        state.clients.head = client;
        state.clients.tcp_index.putNoClobber(gpa, client_id, client) catch @panic("oom");
        errdefer assert(state.clients.tcp_index.remove(client_id));

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();

        const hs = try state.host.computeDelta(
            arena.allocator(),
            &state.clients,
            client_id,
            cmd.max_uid,
            state.id.last,
        );

        try client.queueTcpPackets(io, gpa, &.{
            .{ .authenticate_reply = .{
                .protocol_version = 1,
                .result = .{ .authorized = client_id },
            } },
            .{ .host_sync = hs },
        });
    }

    fn bufferIndex(deque: *const std.Deque(awebo.Message), index: usize) usize {
        // This function is written in this way to avoid overflow and
        // expensive division.
        const head_len = deque.buffer.len - deque.head;
        if (index < head_len) {
            return deque.head + index;
        } else {
            return index - head_len;
        }
    }

    fn channelCreate(client: *Client, io: Io, gpa: Allocator, cc: *const proto.client.ChannelCreate) !void {
        assert(cc.kind == .chat);

        const locked = lockState(io);
        defer locked.unlock(io);
        const state = locked.state;

        if (state.host.channels.name(cc.name) != null) {
            try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                .request_tag = .channel_create,
                .origin = cc.origin,
                .result = .{ .err = .{ .code = @backingInt(proto.client.ChannelCreate.Error.name_taken) } },
            } }});
            return;
        }

        const uid = state.id.new(proto.Uid);
        const channel_id = cqs.insert_channel.runReturning(@src(), db, .id, .{
            .update_uid = uid,
            .sort = 0,
            .name = cc.name,
            .kind = cc.kind,
            .privacy = .private,
        });

        const channel: awebo.Channel = .{
            .id = channel_id,
            .update_uid = uid,
            .name = cc.name,
            .kind = switch (cc.kind) {
                .chat => .{ .chat = .{} },
                .voice => .{ .voice = .{} },
            },
            .privacy = .private,
        };

        try state.host.channels.set(gpa, channel);

        try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
            .request_tag = .channel_create,
            .origin = cc.origin,
            .result = .ok,
        } }});

        try client.queueTcpPackets(io, gpa, &.{.{ .channel_update = .{
            .id = channel.id,
            .update_uid = channel.update_uid,
            .name = channel.name,
            .privacy = channel.privacy,
            .kind = channel.kind,
        } }});
    }

    fn callJoinRequest(client: *Client, io: Io, gpa: Allocator, cmd: *const proto.client.CallJoin) !void {
        const log = client.scopedLog();

        // TODO: decide if we should noop when old_voice == new voice
        {
            const locked = lockState(io);
            defer locked.unlock(io);
            const state = locked.state;

            {
                const gop = try state.client_limits.getOrPut(gpa, client.authenticated.?);
                if (!gop.found_existing) gop.value_ptr.* = .init(io, .user_action);

                const limiter = gop.value_ptr;

                limiter.takeToken(io, .user_action) catch {
                    log.debug("user {} exceeded user action limit", .{client.authenticated.?});
                    try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                        .request_tag = .call_join,
                        .origin = cmd.origin,
                        .result = .rate_limit,
                    } }});
                    return;
                };
            }

            if (client.voice) |old_voice| {
                const gop = try state.clients.voice_index.getOrPutValue(
                    gpa,
                    old_voice.id,
                    .{},
                );

                _ = gop.value_ptr.swapRemove(client);
            }

            client.voice = .{
                .id = cmd.voice,
                .nonce = 12345,
            };

            const gop = try state.clients.voice_index.getOrPutValue(
                gpa,
                cmd.voice,
                .{},
            );
            errdefer assert(state.clients.voice_index.remove(cmd.voice));

            try gop.value_ptr.put(gpa, client, .{
                .muted = cmd.muted,
                .muted_server = false,
                .deafened = cmd.deafened,
                .watching = .empty,
                .share = .{ .screen = null, .camera = null },
            });
        }

        try client.queueTcpPackets(io, gpa, &.{.{
            .media_connection_details = .{
                .voice = cmd.voice,
                .nonce = 12345, // number chosen by me, guaranteed to be random!
            },
        }});
    }

    fn callUpdateRequest(client: *Client, io: Io, gpa: Allocator, cmd: *const proto.client.CallUpdate) !void {
        const log = client.scopedLog();

        {
            const locked = lockState(io);
            defer locked.unlock(io);
            const state = locked.state;

            {
                const gop = try state.client_limits.getOrPut(gpa, client.authenticated.?);
                if (!gop.found_existing) gop.value_ptr.* = .init(io, .user_action);

                const limiter = gop.value_ptr;

                limiter.takeToken(io, .user_action) catch {
                    log.debug("user {} exceeded user action limit", .{client.authenticated.?});
                    try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                        .request_tag = .call_update,
                        .origin = 0,
                        .result = .rate_limit,
                    } }});
                    return;
                };
            }

            const voice = client.voice orelse {
                log.debug("client sent an update while not in a call", .{});
                return;
            };

            const room = state.clients.voice_index.getPtr(voice.id) orelse {
                log.debug("client sent an update while in a call but the room didn't exist!", .{});
                return;
            };
            const caller_state = room.getPtr(client) orelse {
                log.debug("client sent an update while in a call but there was no corresponding awebo.Caller!", .{});
                return;
            };

            caller_state.muted = cmd.muted;
            caller_state.deafened = cmd.deafened;

            state.tcpBroadcast(io, gpa, &.{.{ .callers_update = .{
                .id = client.authenticated.?,
                .action = .{ .audio = .{
                    .muted = cmd.muted,
                    .muted_server = caller_state.muted_server,
                    .deafened = cmd.deafened,
                } },
            } }});
        }
    }

    fn callShareBeginRequest(client: *Client, io: Io, gpa: Allocator, cmd: *const proto.client.CallShareBegin) !void {
        const log = client.scopedLog();

        log.debug("share begin request: {}", .{cmd});

        {
            const locked = lockState(io);
            defer locked.unlock(io);
            const state = locked.state;

            {
                const gop = try state.client_limits.getOrPut(gpa, client.authenticated.?);
                if (!gop.found_existing) gop.value_ptr.* = .init(io, .user_action);

                const limiter = gop.value_ptr;

                limiter.takeToken(io, .user_action) catch {
                    log.debug("user {} exceeded user action limit", .{client.authenticated.?});
                    try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                        .request_tag = .call_share_begin,
                        .origin = cmd.origin,
                        .result = .rate_limit,
                    } }});
                    return;
                };
            }

            const voice = client.voice orelse {
                log.debug("client sent a begin share request while not in a call", .{});
                return;
            };

            const room = state.clients.voice_index.getPtr(voice.id) orelse {
                log.debug("client sent a begin share request while in a call but the room didn't exist!", .{});
                return;
            };

            const caller_state = room.getPtr(client) orelse {
                log.debug("client sent a abegin share request while in a call but there was no corresponding awebo.Caller!", .{});
                return;
            };

            switch (cmd.kind) {
                else => {
                    // client should not be attempting any other value
                    client.deinit(io, gpa, state);
                    return;
                },
                .screen => {
                    if (caller_state.share.screen != null) {
                        // Client is in a corrupted state.
                        client.deinit(io, gpa, state);
                        return;
                    }
                    caller_state.share.screen = cmd.format;
                },
                .camera => {
                    if (caller_state.share.camera != null) {
                        // Client is in a corrupted state.
                        client.deinit(io, gpa, state);
                        return;
                    }
                    caller_state.share.camera = cmd.format;
                },
            }

            state.tcpBroadcast(io, gpa, &.{.{ .callers_update = .{
                .id = client.authenticated.?,
                .action = .{ .share_begin = .{
                    .kind = switch (cmd.kind) {
                        .camera => .camera,
                        .screen => .screen,
                        else => unreachable,
                    },
                    .format = cmd.format,
                } },
            } }});
        }
    }

    fn callShareWatchRequest(client: *Client, io: Io, gpa: Allocator, cmd: *const proto.client.CallShareWatch) !void {
        const log = client.scopedLog();

        {
            const locked = lockState(io);
            defer locked.unlock(io);
            const state = locked.state;

            {
                const gop = try state.client_limits.getOrPut(gpa, client.authenticated.?);
                if (!gop.found_existing) gop.value_ptr.* = .init(io, .user_action);

                const limiter = gop.value_ptr;

                limiter.takeToken(io, .user_action) catch {
                    log.debug("user {} exceeded user action limit", .{client.authenticated.?});
                    try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                        .request_tag = .call_share_watch,
                        .origin = cmd.origin,
                        .result = .rate_limit,
                    } }});
                    return;
                };
            }

            const voice = client.voice orelse {
                log.debug("client sent a share watch request while not in a call", .{});
                return;
            };

            const room = state.clients.voice_index.getPtr(voice.id) orelse {
                log.debug("client sent a share watch request while in a call but the room didn't exist!", .{});
                return;
            };

            const caller_state = room.getPtr(client) orelse {
                log.debug("client sent a share watch request while in a call but there was no corresponding awebo.Caller!", .{});
                return;
            };

            switch (cmd.stream.kind) {
                .voice, .reserved => {
                    // Invalid values, client is in a corrupted state.
                    client.deinit(io, gpa, state);
                    return;
                },
                .camera => {
                    switch (cmd.action) {
                        .join => {
                            if (caller_state.watching.contains(cmd.stream)) {
                                log.debug("client trying to join a stream that it's already watching'", .{});
                                client.deinit(io, gpa, state);
                                return;
                            }

                            const streamer_client = state.clients.tcp_index.get(cmd.stream.client_id) orelse {
                                log.debug("client trying to join a stream of a disconnected user", .{});
                                return;
                            };

                            const streamer_state = room.getPtr(streamer_client) orelse {
                                log.debug("client tried to watch a stream for a user that is not in the call", .{});
                                return;
                            };

                            if (streamer_state.share.camera == null) {
                                log.debug("client tried to watch a stream that doesn't exist'", .{});
                                return;
                            }

                            try caller_state.watching.put(gpa, cmd.stream, {});
                        },
                        .leave => {
                            if (!caller_state.watching.contains(cmd.stream)) {
                                log.debug("client trying to leave a stream that it's not watching'", .{});
                                client.deinit(io, gpa, state);
                                return;
                            }

                            const streamer_client = state.clients.tcp_index.get(cmd.stream.client_id) orelse {
                                log.debug("client trying to leave a stream of a disconnected user", .{});
                                return;
                            };

                            const streamer_state = room.getPtr(streamer_client) orelse {
                                log.debug("client tried to leave a stream for a user that is not in the call", .{});
                                return;
                            };

                            if (streamer_state.share.screen == null) {
                                log.debug("client tried to leave a stream that doesn't exist'", .{});
                                return;
                            }

                            assert(caller_state.watching.swapRemove(cmd.stream));
                        },
                    }
                },
                .screen => {
                    switch (cmd.action) {
                        .join => {
                            if (caller_state.watching.contains(cmd.stream)) {
                                log.debug("client trying to join a stream that it's already watching'", .{});
                                client.deinit(io, gpa, state);
                                return;
                            }

                            try caller_state.watching.put(gpa, cmd.stream, {});
                        },
                        .leave => {
                            if (!caller_state.watching.contains(cmd.stream)) {
                                log.debug("client trying to leave a stream that it's not watching'", .{});
                                client.deinit(io, gpa, state);
                                return;
                            }

                            assert(caller_state.watching.swapRemove(cmd.stream));
                        },
                    }
                },
            }
            state.tcpBroadcast(io, gpa, &.{.{ .callers_update = .{
                .id = client.authenticated.?,
                .action = switch (cmd.action) {
                    .join => .{ .share_start_watching = cmd.stream },
                    .leave => .{ .share_stop_watching = cmd.stream },
                },
            } }});
        }
    }

    fn callShareEndRequest(client: *Client, io: Io, gpa: Allocator, cmd: *const proto.client.CallShareEnd) !void {
        const log = client.scopedLog();

        {
            const locked = lockState(io);
            defer locked.unlock(io);
            const state = locked.state;

            {
                const gop = try state.client_limits.getOrPut(gpa, client.authenticated.?);
                if (!gop.found_existing) gop.value_ptr.* = .init(io, .user_action);

                const limiter = gop.value_ptr;

                limiter.takeToken(io, .user_action) catch {
                    log.debug("user {} exceeded user action limit", .{client.authenticated.?});
                    try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                        .request_tag = .call_share_end,
                        .origin = 0,
                        .result = .rate_limit,
                    } }});
                    return;
                };
            }

            const voice = client.voice orelse {
                log.debug("client sent a begin share request while not in a call", .{});
                return;
            };

            const room = state.clients.voice_index.getPtr(voice.id) orelse {
                log.debug("client sent a begin share request while in a call but the room didn't exist!", .{});
                return;
            };

            const caller_state = room.getPtr(client) orelse {
                log.debug("client sent a abegin share request while in a call but there was no corresponding awebo.Caller!", .{});
                return;
            };

            switch (cmd.kind) {
                .screen => {
                    if (caller_state.share.screen == null) return; // noop
                    caller_state.share.screen = null;
                    for (room.values()) |*viewer_state| {
                        _ = viewer_state.watching.swapRemove(.{
                            .client_id = client.authenticated.?,
                            .kind = .screen,
                        });
                    }
                },
                .camera => {
                    if (caller_state.share.camera == null) return; // noop
                    caller_state.share.camera = null;
                    for (room.values()) |*viewer_state| {
                        _ = viewer_state.watching.swapRemove(.{
                            .client_id = client.authenticated.?,
                            .kind = .camera,
                        });
                    }
                },
            }

            state.tcpBroadcast(io, gpa, &.{.{ .callers_update = .{
                .id = client.authenticated.?,
                .action = .{ .share_end = switch (cmd.kind) {
                    .screen => .screen,
                    .camera => .camera,
                } },
            } }});
        }
    }

    fn callLeaveRequest(client: *Client, io: Io, gpa: Allocator) !void {
        const log = client.scopedLog();

        {
            const locked = lockState(io);
            defer locked.unlock(io);
            const state = locked.state;

            // If the action results in the client leaving a channel, it
            // should not be subject to rate limiting, but it MUST be
            // subject to rate limiting if the request results in a noop.
            const was_noop = !state.removeFromCall(io, gpa, client);
            if (was_noop) {
                const gop = try state.client_limits.getOrPut(gpa, client.authenticated.?);
                if (!gop.found_existing) gop.value_ptr.* = .init(io, .user_action);

                const limiter = gop.value_ptr;

                limiter.takeToken(io, .user_action) catch {
                    log.debug("user {} exceeded user action limit", .{client.authenticated.?});
                    try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                        .request_tag = .call_join,
                        .origin = 0,
                        .result = .rate_limit,
                    } }});
                    return;
                };
            }
        }
    }

    fn chatTypingNotifyRequest(client: *Client, io: Io, gpa: Allocator, ctn: *const proto.client.ChatTypingNotify) !void {
        const log = client.scopedLog();

        const locked = lockState(io);
        defer locked.unlock(io);
        const state = locked.state;

        const gop = try state.client_limits.getOrPut(gpa, client.authenticated.?);
        if (!gop.found_existing) gop.value_ptr.* = .init(io, .user_action);

        const limiter = gop.value_ptr;

        limiter.takeToken(io, .user_action) catch {
            log.debug("exceeded user action limit", .{});
            return;
        };

        const channel = state.host.channels.get(ctn.channel) orelse {
            log.debug("unknown channel", .{});
            return;
        };

        state.tcpBroadcast(io, gpa, &.{.{ .chat_typing = .{
            .uid = client.authenticated.?.user_id,
            .channel = channel.id,
        } }});
    }

    fn chatMessageSendRequest(client: *Client, io: Io, gpa: Allocator, cms: *const proto.client.ChatMessageSend) !void {
        const log = client.scopedLog();

        const locked = lockState(io);
        defer locked.unlock(io);
        const state = locked.state;

        const gop = try state.client_limits.getOrPut(gpa, client.authenticated.?);
        if (!gop.found_existing) gop.value_ptr.* = .init(io, .user_action);

        const limiter = gop.value_ptr;

        limiter.takeToken(io, .user_action) catch {
            log.debug("exceeded user action limit", .{});
            try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                .request_tag = .chat_message_send,
                .origin = cms.origin,
                .result = .rate_limit,
            } }});
            return;
        };

        const channel = state.host.channels.get(cms.channel) orelse {
            log.debug("unknown channel", .{});
            try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                .request_tag = .chat_message_send,
                .origin = cms.origin,
                .result = .{ .err = .{ .code = @backingInt(proto.client.ChatMessageSend.Error.unknown_channel) } },
            } }});
            return;
        };

        const new: awebo.Message = .{
            .id = state.id.new(proto.message.Id),
            .origin = cms.origin,
            .created = .now(io, state.host.epoch),
            .update_uid = null,
            .kind = .chat,
            .author = client.authenticated.?.user_id,
            .text = cms.text,
        };

        log.debug("adding new message: {f}", .{new});
        try channel.kind.chat.server.messages.pushNew(gpa, new);
        cqs.insert_message.run(@src(), db, .{
            .uid = new.id,
            .origin = new.origin,
            .created = new.created,
            .update_uid = new.update_uid,
            .channel = channel.id,
            .kind = new.kind,
            .author = new.author,
            .body = new.text,
        });

        state.tcpBroadcast(io, gpa, &.{.{ .chat_message_new = .{
            .origin = cms.origin,
            .channel = cms.channel,
            .msg = .{
                .id = new.id,
                .origin = new.origin,
                .created = new.created,
                .update_uid = new.update_uid,
                .kind = new.kind.toProto().?,
                .author = new.author,
                .text = new.text,
            },
        } }});
    }

    fn chatHistoryGet(client: *Client, io: Io, gpa: Allocator, chg: *const proto.client.ChatHistoryGet) !void {
        const log = client.scopedLog();

        const locked = lockState(io);
        defer locked.unlock(io);
        const state = locked.state;

        const gop = try state.client_limits.getOrPut(gpa, client.authenticated.?);
        if (!gop.found_existing) gop.value_ptr.* = .init(io, .user_action);

        const limiter = gop.value_ptr;

        limiter.takeToken(io, .user_action) catch {
            log.debug("exceeded user action limit", .{});
            try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                .request_tag = .chat_history_get,
                .origin = chg.origin,
                .result = .rate_limit,
            } }});
            return;
        };

        const channel = state.host.channels.get(chg.chat_channel) orelse {
            log.debug("unknown channel", .{});
            try client.queueTcpPackets(io, gpa, &.{.{ .client_request_reply = .{
                .request_tag = .chat_history_get,
                .origin = chg.origin,
                .result = .{ .err = .{ .code = @backingInt(proto.client.ChatHistoryGet.Error.unknown_channel) } },
            } }});
            return;
        };
        _ = channel;

        switch (chg.direction) {
            .older => try chatHistoryGetInner(io, gpa, chg, client, qs.select_chat_history.run(@src(), db, .{
                .channel = chg.chat_channel,
                .below_uid = @fromBackingInt(@backingInt(chg.from_uid) +| 1),
                .limit = awebo.Channel.window_size,
            })),
            .newer => try chatHistoryGetInner(io, gpa, chg, client, qs.select_chat_present.run(@src(), db, .{
                .channel = chg.chat_channel,
                .above_uid = @fromBackingInt(@backingInt(chg.from_uid) -| 1),
                .limit = awebo.Channel.window_size,
            })),
        }
    }

    fn chatHistoryGetInner(
        io: Io,
        gpa: Allocator,
        chg: *const proto.client.ChatHistoryGet,
        client: *Client,
        outer_rs: anytype,
    ) !void {
        var rs = outer_rs;
        var messages: std.ArrayList(proto.message.Update) = .empty;
        defer {
            for (messages.items) |m| gpa.free(m.text);
            messages.deinit(gpa);
        }

        while (rs.next()) |r| {
            try messages.append(gpa, .{
                .id = r.get(.uid),
                .origin = r.get(.origin),
                .created = r.get(.created),
                .update_uid = r.get(.update_uid),
                .kind = r.get(.kind).toProto().?,
                .author = r.get(.author),
                // TODO: we need protocol metaprogramming to skip this copy
                .text = try r.text(gpa, .body),
            });
        }

        try client.queueTcpPackets(io, gpa, &.{.{ .chat_history = .{
            .channel = chg.chat_channel,
            .origin = chg.origin,
            .history = messages.items,
        } }});
    }

    fn searchMessages(client: *Client, io: Io, gpa: Allocator, sm: *const proto.client.SearchMessages) !void {
        const locked = lockState(io);
        defer locked.unlock(io);

        var results: std.ArrayList(proto.server.SearchMessagesReply.Result) = .empty;
        defer results.deinit(gpa);

        var rows = qs.search_messages.run(@src(), db, .{
            .query = sm.query,
        });
        while (rows.next()) |row| {
            const result = try results.addOne(gpa);
            result.* = .{
                .channel = row.get(.channel),
                .preview = .{
                    .id = row.get(.message_id),
                    .origin = row.get(.message_origin),
                    .created = row.get(.message_created),
                    .update_uid = row.get(.message_update_uid),
                    .kind = .chat,
                    .author = row.get(.message_author),
                    .text = try row.text(gpa, .message_hl_text),
                },
            };
        }

        try client.queueTcpPackets(io, gpa, &.{.{ .search_messages_reply = .{
            .origin = sm.origin,
            .results = results.items,
        } }});
    }

    /// Logger for user-specific operations.
    /// Prefixes each line with the IP address and user id of the current client.
    pub fn scopedLog(client: *const Client) ClientLog {
        return .{ .client = client };
    }

    pub const ClientLog = struct {
        client: *const Client,
        const fmt_prefix = "{f} ({?f}) ";
        pub fn debug(l: ClientLog, comptime fmt: []const u8, args: anytype) void {
            server_log.debug(fmt_prefix ++ fmt, .{ l.client.tcp.stream.socket.address, l.client.authenticated } ++ args);
        }
        pub fn info(l: ClientLog, comptime fmt: []const u8, args: anytype) void {
            server_log.info(fmt_prefix ++ fmt, .{ l.client.tcp.stream.socket.address, l.client.authenticated } ++ args);
        }
        pub fn err(l: ClientLog, comptime fmt: []const u8, args: anytype) void {
            server_log.err(fmt_prefix ++ fmt, .{ l.client.tcp.stream.socket.address, l.client.authenticated } ++ args);
        }
    };
};

pub fn lockState(io: Io) Locked {
    mutex.lockUncancelable(io);
    return .{ .state = &___state };
}

var mutex: Io.Mutex = .init;
pub const Locked = struct {
    state: *State,

    pub fn unlock(l: Locked, io: Io) void {
        _ = l;
        mutex.unlock(io);
    }
};

var db: Database = undefined;
var qs: Queries = undefined;
var cqs: Database.CommonQueries = undefined;

pub const State = @TypeOf(___state);
var ___state: struct {
    // clock: awebo.Clock = undefined,
    id: awebo.IdGenerator = undefined,
    settings: Settings = undefined,
    host: Host = .{},
    /// Per-user rate limiters, use User.Id to index into the array
    client_limits: std.AutoHashMapUnmanaged(proto.client.Id, RateLimiter) = .empty,
    clients: struct {
        head: ?*Client = null,

        tcp_index: std.AutoHashMapUnmanaged(proto.client.Id, *Client) = .{},

        /// Clients gain a udp address when they connect to a call.
        udp_index: std.AutoHashMapUnmanaged(Io.net.IpAddress, *Client) = .{},

        /// Clients that express an intent to be in a voice call.
        /// Not all clients listed here have a UDP address yet.
        voice_index: std.AutoHashMapUnmanaged(
            proto.channel.Id,
            std.AutoArrayHashMapUnmanaged(*Client, struct {
                muted: bool,
                muted_server: bool,
                deafened: bool,
                watching: std.array_hash_map.Auto(proto.media.StreamId, void),
                share: struct {
                    screen: ?proto.media.Format,
                    camera: ?proto.media.Format,
                },
            }),
        ) = .{},

        fn deinit(self: *@This(), gpa: Allocator) void {
            assert(self.head == null);

            assert(self.tcp_index.count() == 0);
            self.tcp_index.deinit(gpa);

            assert(self.udp_index.count() == 0);
            self.udp_index.deinit(gpa);

            assert(self.voice_index.count() == 0);
            self.voice_index.deinit(gpa);
        }
    } = .{},

    fn init(state: *State, io: Io, gpa: Allocator) !void {
        _ = io;
        const latest_uid = cqs.select_max_uid.run(@src(), db, .{}).?.get(.max_uid);
        const settings = blk: {
            var settings: Settings = undefined;

            var rows = cqs.select_host_kvs.run(@src(), db, .{});

            outer: while (rows.next()) |r| {
                const key = r.textNoDupe(.key);
                const info = @typeInfo(Settings).@"struct";
                inline for (info.field_names, info.field_types) |f_name, f_type| {
                    if (std.mem.eql(u8, f_name, key)) {
                        @field(settings, f_name) = switch (f_type) {
                            []const u8 => try r.text(gpa, .value),
                            else => r.getAs(f_type, .value),
                        };
                        continue :outer;
                    }
                }
            }

            break :blk settings;
        };

        const host: awebo.Host = host: {
            const users = blk: {
                var rs = cqs.select_users.run(@src(), db, .{});
                var users: awebo.Host.Users = .{};

                while (rs.next()) |r| {
                    try users.set(gpa, .{
                        .id = r.get(.id),
                        .created = r.get(.created),
                        .update_uid = r.get(.update_uid),
                        .handle = try r.text(gpa, .handle),
                        .display_name = try r.text(gpa, .display_name),
                        .invited_by = r.get(.invited_by),
                        .power = r.get(.power),
                        .avatar = "",
                    });
                }
                break :blk users;
            };

            const channels = blk: {
                var rs = cqs.select_channels.run(@src(), db, .{});

                var channels: awebo.Host.Channels = .{};
                while (rs.next()) |r| {
                    const kind = r.get(.kind);
                    var channel: awebo.Channel = .{
                        .id = r.get(.id),
                        .name = try r.text(gpa, .name),
                        .update_uid = r.get(.update_uid),
                        .privacy = r.get(.privacy),
                        .kind = switch (kind) {
                            .chat => .{ .chat = .{} },
                            .voice => .{ .voice = .{} },
                        },
                    };

                    if (channel.kind == .chat) {
                        var msgs = cqs.select_channel_messages.run(@src(), db, .{
                            .channel = channel.id,
                            .limit = awebo.Channel.window_size,
                        });

                        while (msgs.next()) |m| {
                            const m_kind = m.get(.kind);
                            assert(m_kind != .missing_messages_older and m_kind != .missing_messages_newer);
                            const msg: awebo.Message = .{
                                .id = m.get(.uid),
                                .origin = m.get(.origin),
                                .created = m.get(.created),
                                .update_uid = m.get(.update_uid),
                                .kind = m_kind,
                                .author = m.get(.author),
                                .text = try m.text(gpa, .body),
                            };
                            try channel.kind.chat.server.messages.backfill(gpa, msg);
                            server_log.debug("loaded chat message: {f}", .{msg});
                        }
                    }

                    try channels.set(gpa, channel);
                    server_log.debug("loaded {f}", .{channel});
                }

                break :blk channels;
            };

            break :host .{
                .name = settings.name,
                .channels = channels,
                .users = users,
                .epoch = settings.epoch,
            };
        };

        state.* = .{
            .id = .init(latest_uid),
            .settings = settings,
            .host = host,
        };
    }

    fn deinit(state: *State, gpa: Allocator) void {
        if (builtin.mode != .debug) return;

        state.host.deinit(gpa);
        state.clients.deinit(gpa);
        state.client_limits.deinit(gpa);
    }

    fn setUdp(state: *State, gpa: Allocator, client: *Client, addr: Io.net.IpAddress) void {
        std.debug.assert(client.udp == null);

        client.udp = .{
            .addr = addr,
            .last_msg_ms = state.id.new(u64),
        };

        server_log.debug("setting {f}", .{addr});

        state.clients.udp_index.put(gpa, addr, client) catch unreachable;
    }

    /// Returns whether the user was in a call or not
    fn removeFromCall(state: *State, io: Io, gpa: Allocator, client: *Client) bool {
        const vid = if (client.voice) |v| v.id else return false;
        _ = state.removeUdp(io, gpa, client);
        client.voice = null;

        const room = state.clients.voice_index.getPtr(vid).?;
        {
            var kv = room.fetchSwapRemove(client).?;
            kv.value.watching.deinit(gpa);
            for (room.values()) |*cs| {
                _ = cs.watching.swapRemove(.{
                    .client_id = client.authenticated.?,
                    .kind = .screen,
                });
            }
        }
        if (room.count() == 0) {
            var kv = state.clients.voice_index.fetchRemove(vid).?;
            kv.value.deinit(gpa);
        }

        return true;
    }

    fn removeUdp(state: *State, io: Io, gpa: Allocator, client: *Client) bool {
        server_log.debug("CU LEAVE = {}", .{client.authenticated.?});

        state.tcpBroadcast(io, gpa, &.{.{ .callers_update = .{
            .id = client.authenticated.?,
            .action = .leave,
        } }});

        if (client.udp) |udp| {
            _ = state.clients.udp_index.remove(udp.addr);
            client.udp = null;
        }

        return true;
    }

    fn tcpBroadcast(state: *State, io: Io, gpa: Allocator, packets: []const proto.server.Packet) void {
        const count = state.clients.tcp_index.count();
        if (count == 0) return;

        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();

        for (packets) |*packet| {
            packet.write(&aw.writer) catch |err| switch (err) {
                error.WriteFailed => oom(),
                error.SliceTooBig => @panic("tried to serialize invalid packet"),
            };
        }

        var i: usize = 0;
        var maybe_cur: ?*Client = state.clients.head;
        while (maybe_cur) |cur| : ({
            maybe_cur = cur.next;
            i += 1;
        }) {
            const duped = gpa.dupe(u8, aw.written()) catch |err| switch (err) {
                error.OutOfMemory => oom(),
            };
            // TODO: this needs to be a tryPut + client disconnection if the queue is full
            cur.tcp.queue.putOne(io, duped) catch @panic("TODO");
        }
        assert(i == count);
    }
} = .{};

// const zqlite = @import("zqlite");
// const Event = enum(c_int) {
//     insert = zqlite.c.SQLITE_INSERT,
//     update = zqlite.c.SQLITE_UPDATE,
//     delete = zqlite.c.SQLITE_DELETE,
// };
// pub export fn onDbChange(
//     userdata: ?*anyopaque,
//     event_raw: c_int,
//     database: ?[*:0]const u8,
//     table: ?[*:0]const u8,
//     rowid: c_longlong,
// ) void {
//     _ = userdata;
//     const event: Event = @enumFromInt(event_raw);
//     log.debug("DB(event: {t} database: '{?s}' table: '{?s}' rowid: {})", .{ event, database, table, rowid });
// }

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

fn oom() noreturn {
    cli.fatal("oom", .{});
}

fn fatalIo(err: anyerror) noreturn {
    cli.fatal("unable to perform I/O operation: {t}", .{err});
}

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

/// Returns a user given its username and password.
/// Validation logic is part of this function to make efficient use of the memory returned from sqlite,
/// which becomes invalid as soon as the relative `Row` is deinited.
/// On success dupes `username`.
fn getUserByLogin(
    io: Io,
    gpa: Allocator,
    username: []const u8,
    password: []const u8,
) error{ NotFound, Password }!awebo.User {
    const maybe_pswd_row = qs.select_password.run(@src(), db, .{ .handle = username });
    const pswd_row = maybe_pswd_row orelse {
        std.crypto.pwhash.argon2.strVerify("bananarama123", password, .{ .allocator = gpa }, io) catch {};
        return error.NotFound;
    };

    const pswd_hash = pswd_row.textNoDupe(.hash);

    std.crypto.pwhash.argon2.strVerify(pswd_hash, password, .{ .allocator = gpa }, io) catch |err| switch (err) {
        error.PasswordVerificationFailed => return error.Password,
        error.OutOfMemory => oom(),
        else => fatalIo(err),
    };

    const r = qs.select_user_by_handle.run(@src(), db, .{
        .handle = username,
    }) orelse return error.NotFound;

    return .{
        .id = r.get(.id),
        .created = r.get(.created),
        .power = r.get(.power),
        .display_name = r.text(gpa, .display_name) catch oom(),
        .update_uid = r.get(.update_uid),
        .avatar = r.text(gpa, .avatar) catch oom(),
        .handle = gpa.dupe(u8, username) catch oom(),
        .invited_by = r.get(.invited_by),
        .server = .{
            .pswd_hash = gpa.dupe(u8, pswd_hash) catch oom(),
        },
    };
}

fn serverPermission(
    user: *const awebo.User,
    key: awebo.permissions.Server.Enum,
) bool {
    const user_id = user.id;
    const user_default = @field(awebo.permissions.Server{}, @tagName(key));

    switch (user.power) {
        .banned => return false,
        .admin, .owner => return true,
        .user, .moderator => {},
    }

    const r = qs.select_permission.run(@src(), db, .{
        .user = user_id,
        .kind = .server,
        .key = key,
    }) orelse return user_default;

    server_log.debug("found {t} perm for user '{s}': {}", .{
        key, user.handle, r.get(.value),
    });

    return r.get(.value);
}

pub const Queries = struct {
    select_password: Query(
        \\SELECT hash FROM passwords WHERE handle = ?
    , .{
        .kind = .row,
        .cols = struct { hash: []const u8 },
        .args = struct { handle: []const u8 },
    }),

    select_user_by_handle: Query(
        \\SELECT id, created, display_name, update_uid, power, invited_by, avatar FROM users
        \\WHERE handle = ?;
    , .{
        .kind = .row,
        .cols = struct {
            id: proto.user.Id,
            created: proto.Date,
            display_name: []const u8,
            update_uid: proto.Uid,
            power: proto.user.Power,
            invited_by: ?proto.user.Id,
            avatar: []const u8,
        },
        .args = struct { handle: []const u8 },
    }),

    select_chat_history: @FieldType(Database.CommonQueries, "select_chat_history"),
    select_chat_present: @FieldType(Database.CommonQueries, "select_chat_present"),

    // select_user_permission: Query(
    //     \\SELECT value FROM user_permissions
    //     \\WHERE user = ?1 AND kind = ?2 AND key = ?3;
    // , .{
    //     .kind = .row,
    //     .cols = struct { value: bool },
    //     .args = struct {
    //         user: proto.user.Id,
    //         kind: awebo.permissions.Kind,
    //         key: awebo.permissions.Server.Enum,
    //     },
    // }),

    // select_role_permission: Query(
    //     \\SELECT value FROM role_permissions
    //     \\INNER JOIN user_roles ON user_roles.role == role_permissions.role
    //     \\WHERE kind = ? AND key = ? AND user_roles.user = ?;
    // , .{
    //     .kind = .row,
    //     .cols = struct { value: bool },
    //     .args = struct {
    //         user: proto.user.Id,
    //         kind: awebo.permissions.Kind,
    //         key: awebo.permissions.Server.Enum,
    //     },
    // }),

    select_permission: Query(
        \\SELECT value
        \\FROM (
        \\  SELECT value FROM user_permissions
        \\    WHERE user = ?1 AND kind = ?2 AND key = ?3
        \\  UNION ALL
        \\  SELECT MIN(value) FROM role_permissions
        \\    INNER JOIN user_roles ON user_roles.role == role_permissions.role
        \\    WHERE kind = ? AND key = ? AND user_roles.user = ?
        \\) WHERE value IS NOT NULL LIMIT 1;
    , .{
        .kind = .row,
        .cols = struct { value: bool },
        .args = struct {
            user: proto.user.Id,
            kind: awebo.permissions.Kind,
            key: awebo.permissions.Server.Enum,
        },
    }),

    search_messages: Query(
        \\SELECT
        \\  messages.channel,
        \\  messages.uid,
        \\  messages.origin,
        \\  messages.created,
        \\  messages.update_uid,
        \\  messages.author,
        \\  highlight(messages_search, 2, char(0x20) || char(0x0B), char(0x20) || char(0x0B))
        \\FROM messages_search
        \\INNER JOIN messages on messages_search.rowid = messages.uid
        \\LEFT JOIN users ON messages_search.author == users.id
        \\WHERE messages_search.body MATCH ?1
        \\ORDER BY messages.created DESC;
    , .{
        .kind = .rows,
        .args = struct {
            query: []const u8,
        },
        .cols = struct {
            channel: proto.channel.Id,
            message_id: proto.message.Id,
            message_origin: u64,
            message_created: proto.Date,
            message_update_uid: ?proto.Uid,
            message_author: proto.user.Id,
            message_hl_text: []const u8,
        },
    }),
};

fn tcpId(io: Io) i96 {
    const ts = Io.Clock.awake.now(io);
    return ts.toNanoseconds();
}

test {
    _ = awebo;
}

test "server run queries" {
    const _db: awebo.Database = .init(":memory:", .create);
    defer _db.close();
    _ = _db.initQueries(Queries);
}
