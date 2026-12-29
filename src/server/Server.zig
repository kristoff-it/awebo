const Server = @This();

gpa: Allocator,
io: Io,

db: *const awebo.Database,
qs: *const Queries,
cqs: *const awebo.Database.CommonQueries,
settings: Settings,
uid_gen: awebo.IdGenerator,

mutex: std.Io.Mutex,

packet_serialize_buf: []u8,

channels: std.ArrayList(Channel),
/// Indices map 1--1 to `channels`. Accessed via `ChannelIdAdapter`.
channels_by_id: std.array_hash_map.Auto(void, void),
/// Indices map 1--1 to `channels`. Accessed via `ChannelNameAdapter`.
channels_by_name: std.array_hash_map.Auto(void, void),

clients: std.ArrayList(*Client),
/// Indices map 1--1 to `clients`. Accessed via `ClientIdAdapter`.
clients_by_id: std.array_hash_map.Auto(void, void),

stream_viewers: std.array_hash_map.Auto(struct {
    stream: proto.media.StreamId,
    viewer: proto.client.Id,
}, void),

const Channel = struct {
    id: proto.channel.Id,
    name: []const u8,
    update_uid: proto.Uid,
    privacy: proto.channel.Privacy,
    per_kind: union(proto.channel.Kind) {
        chat: struct {
            messages: Message.Window,
        },
        voice: struct {
            callers_head: ?proto.client.Id,
            callers_tail: ?proto.client.Id,
        },
    },
};

pub fn run(
    io: Io,
    gpa: Allocator,
    db_path: [:0]const u8,
    tcp_listen_addr: Io.net.IpAddress,
    udp_listen_addr: Io.net.IpAddress,
) (Io.Cancelable || Io.ConcurrentError || Allocator.Error || error{AlreadyReported})!noreturn {
    log.info("loading database", .{});

    const db: awebo.Database = .init(db_path, .read_write);
    defer db.close();

    const qs = db.initQueries(Queries);
    defer db.deinitQueries(Queries, &qs);

    const cqs = db.initQueries(awebo.Database.CommonQueries);
    defer db.deinitQueries(awebo.Database.CommonQueries, &cqs);

    var settings_arena: std.heap.ArenaAllocator = .init(gpa);
    defer settings_arena.deinit();

    const settings: Settings = settings: {
        var settings: Settings = .{ .name = "", .epoch = 0 };
        var rows = cqs.select_host_kvs.run(@src(), db, .{});
        rows: while (rows.next()) |r| {
            const key = r.textNoDupe(.key);
            const info = @typeInfo(Settings).@"struct";
            inline for (info.field_names, info.field_types) |f_name, f_type| {
                if (std.mem.eql(u8, f_name, key)) {
                    @field(settings, f_name) = switch (f_type) {
                        []const u8 => try r.text(settings_arena.allocator(), .value),
                        else => r.getAs(f_type, .value),
                    };
                    continue :rows;
                }
            }
        }
        break :settings settings;
    };

    var server: Server = .{
        .gpa = gpa,
        .io = io,
        .db = &db,
        .qs = &qs,
        .cqs = &cqs,
        .settings = settings,
        .uid_gen = .init(cqs.select_max_uid.run(@src(), db, .{}).?.get(.max_uid)),
        .mutex = .init,
        .packet_serialize_buf = &.{},
        .channels = .empty,
        .channels_by_id = .empty,
        .channels_by_name = .empty,
        .clients = .empty,
        .clients_by_id = .empty,
        .stream_viewers = .empty,
    };
    defer server.deinit();

    try server.loadChannels();

    if (options.slow) log.warn("slow mode enabled", .{});

    var tcp_server = tcp_listen_addr.listen(io, .{ .reuse_address = true }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| std.process.fatal("unable to listen on '{f}': {t}", .{ tcp_listen_addr, e }),
    };
    defer tcp_server.deinit(io);

    awebo.network_utils.setTcpNoDelay(io, tcp_server.socket);

    const udp_socket = udp_listen_addr.bind(io, .{ .mode = .dgram, .protocol = .udp }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| std.process.fatal("unable to bind '{f}': {t}", .{ udp_listen_addr, e }),
    };
    defer udp_socket.close(io);

    awebo.network_utils.setUdpDscp(io, udp_socket);
    awebo.network_utils.setUdpBufferSize(io, udp_socket);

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

    const combined_udp_buffers = try gpa.alloc([1280]u8, udp_buf_len);
    defer gpa.free(combined_udp_buffers);
    // No, this isn't just `putAll`: we're pushing a *pointer* to each element of the slice.
    for (combined_udp_buffers) |*buf| udp_available_buffers.putOne(io, buf) catch |err| switch (err) {
        else => |e| return e,
        error.Closed => unreachable, // we never close this queue
    };

    const Select = Io.Select(union(enum) {
        tcp_accept: (Io.Cancelable || Allocator.Error || Io.ConcurrentError || error{AcceptFail})!noreturn,
        udp_receive: (Io.Cancelable || Allocator.Error || error{UdpReceiveFail})!noreturn,
        udp_send: (Io.Cancelable || Allocator.Error)!noreturn,
    });
    var select_buf: [3]Select.Union = undefined;
    var select: Select = .init(io, &select_buf);
    defer select.cancelDiscard();

    try select.concurrent(.tcp_accept, tcpAcceptLoop, .{
        &server,
        &tcp_server,
    });

    try select.concurrent(.udp_receive, udpReceiveLoop, .{
        &server,
        udp_socket,
        &udp_pending_packets,
        &udp_available_buffers,
    });

    try select.concurrent(.udp_send, udpSendLoop, .{
        &server,
        udp_socket,
        &udp_pending_packets,
        &udp_available_buffers,
    });

    log.info("server started, send SIGINT (ctrl+c) to shutdown", .{});
    defer log.info("begin shutdown", .{});

    switch (try select.await()) {
        .tcp_accept => |result| result catch |err| switch (err) {
            error.AcceptFail => {
                log.err("failed to accept tcp connection; exiting", .{});
                return error.AlreadyReported;
            },
            else => |e| return e,
        },

        .udp_receive => |result| result catch |err| switch (err) {
            error.UdpReceiveFail => {
                log.err("failed to read udp socket; exiting", .{});
                return error.AlreadyReported;
            },
            else => |e| return e,
        },

        .udp_send => |result| result catch |err| switch (err) {
            else => |e| return e,
        },
    }
}

fn deinit(server: *Server) void {
    const gpa = server.gpa;

    gpa.free(server.packet_serialize_buf);

    for (server.channels.items) |*channel| {
        gpa.free(channel.name);
        switch (channel.per_kind) {
            .chat => |*chat| chat.messages.deinit(gpa),
            .voice => {},
        }
    }
    server.channels.deinit(gpa);
    server.channels_by_id.deinit(gpa);
    server.channels_by_name.deinit(gpa);

    assert(server.clients.items.len == 0); // all clients are disconnected
    server.clients.deinit(gpa);
    server.clients_by_id.deinit(gpa);

    assert(server.stream_viewers.count() == 0); // all clients are disconnected
    server.stream_viewers.deinit(gpa);
}

fn loadChannels(server: *Server) Allocator.Error!void {
    const gpa = server.gpa;

    assert(server.channels.items.len == 0);
    assert(server.channels_by_id.count() == 0);
    assert(server.channels_by_name.count() == 0);

    var channel_it = server.cqs.select_channels.run(@src(), server.db.*, .{});
    while (channel_it.next()) |channel| {
        server.addChannel(.{
            .id = channel.get(.id),
            .name = channel.textNoDupe(.name),
            .update_uid = channel.get(.update_uid),
            .privacy = channel.get(.privacy),
            .kind = channel.get(.kind),
        }) catch |err| switch (err) {
            error.DuplicateChannelId => @panic("duplicate channel id in database"),
            error.DuplicateChannelName => @panic("duplicate channel name in database"),
            else => |e| return e,
        };
    }

    for (server.channels.items) |*channel| {
        const chat = switch (channel.per_kind) {
            .voice => continue,
            .chat => |*chat| chat,
        };
        var message_it = server.cqs.select_channel_messages.run(@src(), server.db.*, .{
            .channel = channel.id,
            .limit = Message.Window.window_size,
        });
        while (message_it.next()) |message_row| {
            const message: Message = .{
                .id = message_row.get(.uid),
                .origin = message_row.get(.origin),
                .created = message_row.get(.created),
                .update_uid = message_row.get(.update_uid),
                .kind = message_row.get(.kind),
                .author = message_row.get(.author),
                .text = try message_row.text(gpa, .body),
            };
            assert(message.kind != .missing_messages_older);
            assert(message.kind != .missing_messages_newer);
            try chat.messages.backfill(gpa, message);
        }
        log.debug("loaded history for {q}", .{channel.name});
    }
}

pub fn channelNameExists(server: *Server, name: []const u8) bool {
    const name_adapter: ChannelNameAdapter = .{ .server = server };
    return server.channels_by_name.containsAdapted(name, name_adapter);
}

pub fn addChannel(server: *Server, opts: struct {
    id: proto.channel.Id,
    name: []const u8,
    update_uid: proto.Uid,
    privacy: proto.channel.Privacy,
    kind: proto.channel.Kind,
}) (Allocator.Error || error{ DuplicateChannelId, DuplicateChannelName })!void {
    const gpa = server.gpa;

    try server.channels.ensureUnusedCapacity(gpa, 1);
    try server.channels_by_id.ensureUnusedCapacity(gpa, 1);
    try server.channels_by_name.ensureUnusedCapacity(gpa, 1);

    const id_adapter: ChannelIdAdapter = .{ .server = server };
    const id_gop = server.channels_by_id.getOrPutAssumeCapacityAdapted(opts.id, id_adapter);
    if (id_gop.found_existing) return error.DuplicateChannelId;
    errdefer _ = server.channels_by_id.pop().?;
    assert(id_gop.index == server.channels.items.len);

    const name_adapter: ChannelNameAdapter = .{ .server = server };
    const name_gop = server.channels_by_name.getOrPutAssumeCapacityAdapted(opts.name, name_adapter);
    if (name_gop.found_existing) return error.DuplicateChannelName;
    errdefer _ = server.channels_by_name.pop().?;
    assert(name_gop.index == server.channels.items.len);

    const duped_name = try gpa.dupe(u8, opts.name);
    errdefer gpa.free(duped_name);

    server.channels.appendAssumeCapacity(.{
        .id = opts.id,
        .name = duped_name,
        .update_uid = opts.update_uid,
        .privacy = opts.privacy,
        .per_kind = switch (opts.kind) {
            .chat => .{ .chat = .{
                .messages = .{},
            } },
            .voice => .{ .voice = .{
                .callers_head = null,
                .callers_tail = null,
            } },
        },
    });

    log.debug("added channel {q}", .{opts.name});
}

fn tcpAcceptLoop(server: *Server, tcp_server: *Io.net.Server) (Io.Cancelable || Allocator.Error || Io.ConcurrentError || error{AcceptFail})!noreturn {
    const gpa = server.gpa;
    const io = server.io;

    var g: Io.Group = .init;
    defer g.cancel(io);

    var addr_rate_limits: std.array_hash_map.Auto(Io.net.IpAddress, RateLimiter) = .empty;
    defer addr_rate_limits.deinit(gpa);

    while (true) {
        const tcp_stream = tcp_server.accept(io) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| {
                log.err("failed to listen on tcp socket: {t}", .{e});
                return error.AcceptFail;
            },
        };
        errdefer tcp_stream.close(io);

        log.debug("new connnection from {f}", .{tcp_stream.socket.address});

        const gop = try addr_rate_limits.getOrPut(gpa, tcp_stream.socket.address);
        if (!gop.found_existing) gop.value_ptr.* = .init(io, .connect);

        gop.value_ptr.takeToken(io, .connect) catch {
            log.err("{f} reconnection attempt exceeded rate limit", .{tcp_stream.socket.address});
            continue;
        };

        try g.concurrent(io, tcpConnectionHandler, .{ server, tcp_stream });
    }
}

fn tcpConnectionHandler(server: *Server, tcp_stream: Io.net.Stream) Io.Cancelable!void {
    server.tcpConnectionHandlerInner(tcp_stream) catch |err| switch (err) {
        error.OutOfMemory => @panic("out of memory"),
        error.ConcurrencyUnavailable => @panic("concurrency unavailable"),
        else => |e| return e,
    };
}
fn tcpConnectionHandlerInner(
    server: *Server,
    tcp_stream: Io.net.Stream,
) (Io.Cancelable || Allocator.Error || Io.ConcurrentError)!void {
    const gpa = server.gpa;
    const io = server.io;

    defer tcp_stream.close(io);

    var tcp_read_buf: [4096]u8 = undefined;
    var tcp_write_buf: [4096]u8 = undefined;
    var tcp_reader = tcp_stream.reader(io, &tcp_read_buf);
    var tcp_writer = tcp_stream.writer(io, &tcp_write_buf);

    log.info("attempting authentication of new client at {f}", .{tcp_stream.socket.address});

    const client_id = authenticateAndSync(
        server,
        &tcp_reader.interface,
        &tcp_writer.interface,
    ) catch |err| switch (err) {
        error.ReadFailed => switch (tcp_reader.err.?) {
            error.Canceled => |e| return e,
            else => |e| {
                log.warn("client auth failed due to error reading tcp socket: {t}", .{e});
                return;
            },
        },
        error.WriteFailed => switch (tcp_writer.err.?) {
            error.Canceled => |e| return e,
            else => |e| {
                log.warn("client sync failed due to error writing tcp socket: {t}", .{e});
                return;
            },
        },
        error.SliceTooBig => @panic("tried to serialize invalid packet"),
        error.EndOfStream => return,
        error.AuthenticateFail => return,
        else => |e| return e,
    };

    var client: Client = .{
        .id = client_id,
        .rate_limiter = .init(io, .user_action),
        .last_pong_nonce = .init(0),
        .tcp_write_buf_mutex = .init,
        .tcp_write_buf_cond = .init,
        .tcp_write_buf = .empty,
        .tcp_write_buf_oom = false,
        .video_share_extradata_bufs = .initFill(&.{}),
        .media_connection = .inactive,
    };
    defer client.deinit(gpa);

    server.addClientUnlocked(&client) catch |err| switch (err) {
        error.AlreadyConnected => {
            log.warn("disconnecting client who is already connected", .{});
            return;
        },
        else => |e| return e,
    };
    defer server.removeClientUnlocked(&client);

    const Select = Io.Select(union(enum) {
        tcp: (Client.TcpReadLoopError || Client.TcpWriteLoopError)!noreturn,
        ping: (Io.Cancelable || error{ClientUnresponsive})!noreturn,
    });
    var select_buf: [3]Select.Union = undefined;
    var select: Select = .init(io, &select_buf);
    defer select.cancelDiscard();
    try select.concurrent(.tcp, Client.tcpReadLoop, .{ &client, server, &tcp_reader.interface });
    try select.concurrent(.tcp, Client.tcpWriteLoop, .{ &client, server, &tcp_writer.interface });
    try select.concurrent(.ping, Client.pingLoop, .{ &client, server });

    switch (try select.await()) {
        .tcp => |result| result catch |err| switch (err) {
            error.EndOfStream => {
                log.info("client {} gracefully terminated connection", .{client_id});
                return;
            },
            error.ReadFailed => switch (tcp_reader.err.?) {
                error.Canceled => |e| return e,
                else => |e| {
                    log.warn("disconnecting client {} due to error reading tcp socket: {t}", .{ client_id, e });
                    return;
                },
            },
            error.WriteFailed => switch (tcp_writer.err.?) {
                error.Canceled => |e| return e,
                else => |e| {
                    log.warn("disconnecting client {} due to error writing tcp socket: {t}", .{ client_id, e });
                    return;
                },
            },
            error.InvalidPacket => {
                log.warn("disconnecting client {} due to invalid packet", .{client_id});
                return;
            },
            error.TcpRateLimit => {
                log.warn("disconnecting client {} due to incoming packet rate limit", .{client_id});
                return;
            },
            else => |e| return e,
        },
        .ping => |result| result catch |err| switch (err) {
            else => |e| return e,
            error.ClientUnresponsive => {
                log.warn("disconnecting unresponsive client {}", .{client_id});
                return;
            },
        },
    }
}
fn authenticateAndSync(
    server: *Server,
    r: *Io.Reader,
    w: *Io.Writer,
) (Io.Cancelable || Allocator.Error || Io.Reader.Error || Io.Writer.Error || error{ AuthenticateFail, SliceTooBig })!proto.client.Id {
    const gpa = server.gpa;
    const io = server.io;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // TODO: timeout
    const auth_packet: proto.client.Authenticate = auth: {
        const packet = proto.client.Packet.read(arena, r) catch |err| switch (err) {
            error.InvalidPacket => {
                log.err("client auth failed due to invalid 'authenticate' packet", .{});
                return error.AuthenticateFail;
            },
            else => |e| return e,
        };
        break :auth switch (packet) {
            .authenticate => |auth| auth,
            else => |_, packet_tag| {
                log.warn("authentication failed due to unexpected packet tag '{t}'", .{packet_tag});
                return error.AuthenticateFail;
            },
        };
    };

    try server.mutex.lock(io);
    defer server.mutex.unlock(io);

    const password_hash: []const u8 = if (server.qs.select_password.run(
        @src(),
        server.db.*,
        .{ .handle = auth_packet.method.login.username },
    )) |row| hash: {
        break :hash try row.text(arena, .hash);
    } else {
        std.crypto.pwhash.argon2.strVerify(
            "bananarama123",
            auth_packet.method.login.password,
            .{ .allocator = gpa },
            io,
        ) catch |err| switch (err) {
            error.AllocatorRequired => unreachable, // we provided an allocator
            error.Canceled, error.OutOfMemory => |e| return e,
            error.PasswordVerificationFailed => {},
            else => {}, // TODO: this is bad but this error set is weird
        };
        log.info(
            "failed auth attempt for user {q}: unknown username",
            .{auth_packet.method.login.username},
        );
        try proto.server.Packet.write(.{ .authenticate_reply = .{
            .protocol_version = 1,
            .result = .{ .unauthorized = .{ .code = .invalid_credentials } },
        } }, w);
        try w.flush();
        return error.AuthenticateFail;
    };
    std.crypto.pwhash.argon2.strVerify(
        password_hash,
        auth_packet.method.login.password,
        .{ .allocator = gpa },
        io,
    ) catch |err| switch (err) {
        error.AllocatorRequired => unreachable, // we provided an allocator
        error.Canceled, error.OutOfMemory => |e| return e,
        error.PasswordVerificationFailed => {
            log.info(
                "failed auth attempt for user {q}: incorrect password",
                .{auth_packet.method.login.username},
            );
            try proto.server.Packet.write(.{ .authenticate_reply = .{
                .protocol_version = 1,
                .result = .{ .unauthorized = .{ .code = .invalid_credentials } },
            } }, w);
            try w.flush();
            return error.AuthenticateFail;
        },
        else => |e| std.debug.panic("password verification error: {t}", .{e}), // TODO: this is bad but this error set is weird
    };

    const user: User = user: {
        const row = server.qs.select_user_by_handle.run(@src(), server.db.*, .{
            .handle = auth_packet.method.login.username,
        }) orelse {
            @panic("user deleted during authentication");
        };
        break :user .{
            .id = row.get(.id),
            .created = row.get(.created),
            .power = row.get(.power),
            .display_name = try row.text(arena, .display_name),
            .update_uid = row.get(.update_uid),
            .avatar = try row.text(arena, .avatar),
            .handle = try arena.dupe(u8, auth_packet.method.login.username),
            .invited_by = row.get(.invited_by),
        };
    };

    if (!user.checkPermission(server, .authenticate)) {
        log.info(
            "failed auth attempt for user {q}: banned",
            .{auth_packet.method.login.username},
        );
        try proto.server.Packet.write(.{ .authenticate_reply = .{
            .protocol_version = 1,
            .result = .{ .unauthorized = .{ .code = .banned_user } },
        } }, w);
        try w.flush();
        return error.AuthenticateFail;
    }

    const client_id: proto.client.Id = .{
        .user_id = user.id,
        .slot = @fromBackingInt(0), // TODO
    };

    const delta = try server.computeDelta(arena, auth_packet.max_uid);

    try proto.server.Packet.write(.{ .authenticate_reply = .{
        .protocol_version = 1,
        .result = .{ .authorized = client_id },
    } }, w);
    try proto.server.Packet.write(.{ .host_sync = delta }, w);
    try w.flush();

    return client_id;
}

fn computeDelta(
    server: *Server,
    arena: Allocator,
    client_max_uid: proto.Uid,
) Allocator.Error!proto.server.HostSync {
    var delta_users: std.ArrayList(proto.user.Update) = .empty;
    var delta_channels: std.ArrayList(proto.server.HostSync.ChannelDelta) = .empty;

    {
        var rs = server.qs.select_updated_users.run(@src(), server.db.*, .{
            .updated_after = client_max_uid,
        });
        while (rs.next()) |r| {
            try delta_users.append(arena, .{
                .id = r.get(.id),
                .created = r.get(.created),
                .update_uid = r.get(.update_uid),
                .invited_by = r.get(.invited_by),
                .power = r.get(.power),
                .handle = try r.text(arena, .handle),
                .display_name = try r.text(arena, .display_name),
                .avatar = "",
            });
        }
    }

    for (server.channels.items) |*channel| {
        const meta: ?proto.channel.Update = meta: {
            if (channel.update_uid.compare(.lte, client_max_uid)) {
                break :meta null;
            }
            break :meta .{
                .id = channel.id,
                .name = channel.name,
                .update_uid = channel.update_uid,
                .privacy = channel.privacy,
                .kind = channel.per_kind,
            };
        };

        const new_messages: []const proto.message.Update = switch (channel.per_kind) {
            .voice => &.{},
            .chat => |*chat| new_messages: {
                if (chat.messages.latest()) |message| {
                    if (message.id.uid().compare(.lte, client_max_uid)) {
                        break :new_messages &.{};
                    }
                } else {
                    break :new_messages &.{};
                }

                assert(chat.messages.len > 0);

                const orig_tail = chat.messages.tail;
                const orig_len = chat.messages.len;
                defer {
                    chat.messages.tail = orig_tail;
                    chat.messages.len = orig_len;
                }
                while (chat.messages.oldest().?.id.uid().compare(.lte, client_max_uid)) {
                    chat.messages.tail +%= 1;
                    chat.messages.len -= 1;
                }

                const slices = chat.messages.slices();
                const new_messages = try arena.alloc(proto.message.Update, slices[0].len + slices[1].len);
                for (new_messages[0..slices[0].len], slices[0]) |*update, *message| {
                    update.* = .{
                        .id = message.id,
                        .origin = message.origin,
                        .created = message.created,
                        .update_uid = message.update_uid,
                        .kind = message.kind.toProto().?,
                        .author = message.author,
                        .text = message.text,
                    };
                }
                for (new_messages[slices[0].len..], slices[1]) |*update, *message| {
                    update.* = .{
                        .id = message.id,
                        .origin = message.origin,
                        .created = message.created,
                        .update_uid = message.update_uid,
                        .kind = message.kind.toProto().?,
                        .author = message.author,
                        .text = message.text,
                    };
                }
                break :new_messages new_messages;
            },
        };

        if (meta != null or new_messages.len > 0) {
            try delta_channels.append(arena, .{
                .id = channel.id,
                .meta = meta,
                .messages = new_messages,
            });
        }
    }

    var callers: std.ArrayList(proto.server.HostSync.Caller) = .empty;
    for (server.clients.items) |client| {
        const active_call = switch (client.media_connection) {
            .inactive, .starting => continue,
            .active => |*active_call| active_call,
        };
        try callers.append(arena, .{
            .id = client.id,
            .voice = active_call.channel,
            .muted = active_call.muted,
            .muted_server = active_call.muted_server,
            .deafened = active_call.deafened,
            .sharing_camera = if (active_call.video_share.get(.camera)) |s| s.format else null,
            .sharing_screen = if (active_call.video_share.get(.screen)) |s| s.format else null,
        });
    }

    const stream_viewers = try arena.alloc(proto.server.HostSync.StreamViewer, server.stream_viewers.count());
    for (stream_viewers, server.stream_viewers.keys()) |*out, sv| {
        out.* = .{
            .stream_id = sv.stream,
            .viewer_client_id = sv.viewer,
        };
    }

    return .{
        .server_max_uid = server.uid_gen.last,
        .name = server.settings.name,
        .epoch = server.settings.epoch,
        .users = delta_users.items,
        .channels = delta_channels.items,
        .callers = callers.items,
        .stream_viewers = stream_viewers,
    };
}

fn addClientUnlocked(server: *Server, client: *Client) (Io.Cancelable || Allocator.Error || error{AlreadyConnected})!void {
    const gpa = server.gpa;
    const io = server.io;

    try server.mutex.lock(io);
    defer server.mutex.unlock(io);

    try server.clients.ensureUnusedCapacity(gpa, 1);
    try server.clients_by_id.ensureUnusedCapacity(gpa, 1);

    const adapter: ClientIdAdapter = .{ .server = server };
    const gop = server.clients_by_id.getOrPutAssumeCapacityAdapted(client.id, adapter);
    if (gop.found_existing) {
        return error.AlreadyConnected;
    }
    errdefer comptime unreachable;
    assert(gop.index == server.clients.items.len);
    server.clients.appendAssumeCapacity(client);
}
fn removeClientUnlocked(server: *Server, client: *Client) void {
    const io = server.io;

    server.mutex.lockUncancelable(io);
    defer server.mutex.unlock(io);

    {
        const prev_cancel_prot = io.swapCancelProtection(.blocked);
        _ = io.swapCancelProtection(prev_cancel_prot);
        client.leaveAnyActiveCall(server) catch |err| switch (err) {
            error.Canceled => unreachable, // cancel protection enabled
        };
    }

    const adapter: ClientIdAdapter = .{ .server = server };
    const index = server.clients_by_id.getIndexAdapted(client.id, adapter).?;
    assert(server.clients.swapRemove(index) == client);
    server.clients_by_id.swapRemoveAt(index);
}

pub const PacketDest = union(enum) {
    client: *Client,
    all_clients,
    all_clients_except: *Client,
};
pub fn sendTcpPacket(server: *Server, dest: PacketDest, packet: proto.server.Packet) Io.Cancelable!void {
    var packet_aw: Io.Writer.Allocating = .initOwnedSlice(server.gpa, server.packet_serialize_buf);
    defer server.packet_serialize_buf = packet_aw.toArrayList().allocatedSlice();
    packet.write(&packet_aw.writer) catch |err| switch (err) {
        error.WriteFailed => @panic("oom serializing packet"),
        error.SliceTooBig => @panic("attempted to serialize invalid packet"),
    };
    // No `flush` needed on an `Io.Writer.Allocating`
    const packet_slice = packet_aw.written();

    switch (dest) {
        .client => |c| {
            try c.tcpWrite(server, packet_slice);
        },
        .all_clients => {
            for (server.clients.items) |c| {
                try c.tcpWrite(server, packet_slice);
            }
        },
        .all_clients_except => |exclude| {
            for (server.clients.items) |c| {
                if (c == exclude) continue;
                try c.tcpWrite(server, packet_slice);
            }
        },
    }

    if (options.slow) {
        try server.io.sleep(.fromSeconds(1), .real);
    }
}

const ChannelIdAdapter = struct {
    server: *const Server,
    pub fn eql(ctx: ChannelIdAdapter, lhs_key: proto.channel.Id, _: void, rhs_index: usize) bool {
        const rhs_key = ctx.server.channels.items[rhs_index].id;
        return lhs_key == rhs_key;
    }
    pub fn hash(ctx: ChannelIdAdapter, key: proto.channel.Id) u32 {
        _ = ctx;
        return @truncate(std.hash.Wyhash.hash(0, @ptrCast(&key)));
    }
};

const ChannelNameAdapter = struct {
    server: *const Server,
    pub fn eql(ctx: ChannelNameAdapter, lhs_key: []const u8, _: void, rhs_index: usize) bool {
        const rhs_key = ctx.server.channels.items[rhs_index].name;
        return std.mem.eql(u8, lhs_key, rhs_key);
    }
    pub fn hash(ctx: ChannelNameAdapter, key: []const u8) u32 {
        _ = ctx;
        return @truncate(std.hash.Wyhash.hash(0, key));
    }
};

const ClientIdAdapter = struct {
    server: *const Server,
    pub fn eql(ctx: ClientIdAdapter, lhs_key: proto.client.Id, _: void, rhs_index: usize) bool {
        const rhs_key = ctx.server.clients.items[rhs_index].id;
        return lhs_key == rhs_key;
    }
    pub fn hash(ctx: ClientIdAdapter, key: proto.client.Id) u32 {
        _ = ctx;
        const as_int: u32 = @backingInt(key); // coerce to u32 for unique representation
        return @truncate(std.hash.Wyhash.hash(0, @ptrCast(&as_int)));
    }
};

pub fn getChannel(server: *const Server, channel_id: proto.channel.Id) ?*Channel {
    const adapter: ChannelIdAdapter = .{ .server = server };
    const index = server.channels_by_id.getIndexAdapted(channel_id, adapter) orelse return null;
    return &server.channels.items[index];
}
pub fn getClient(server: *const Server, client_id: proto.client.Id) ?*Client {
    const adapter: ClientIdAdapter = .{ .server = server };
    const index = server.clients_by_id.getIndexAdapted(client_id, adapter) orelse return null;
    return server.clients.items[index];
}

/// This function only modifies `server.stream_viewers`. Notably, it does not send any TCP messages
/// to inform clients that the callers are no longer watching the stream.
pub fn removeViewersOfStream(
    server: *Server,
    channel_id: proto.channel.Id,
    stream_id: proto.media.StreamId,
) void {
    assert(stream_id.kind == .camera or stream_id.kind == .screen);
    const channel = server.getChannel(channel_id).?;
    var caller_it: ?proto.client.Id = channel.per_kind.voice.callers_head;
    while (caller_it) |caller_client_id| {
        const caller_client = server.getClient(caller_client_id).?;
        const caller_media_conn = &caller_client.media_connection.active;
        assert(caller_media_conn.channel == channel_id);
        _ = server.stream_viewers.swapRemove(.{
            .stream = stream_id,
            .viewer = caller_client_id,
        });
        caller_it = caller_media_conn.next_in_channel;
    }
}

const User = struct {
    id: proto.user.Id,
    created: proto.Date,
    update_uid: proto.Uid,
    invited_by: ?proto.user.Id,
    power: proto.user.Power,
    handle: []const u8,
    display_name: []const u8,
    avatar: []const u8,

    fn checkPermission(
        user: *const User,
        server: *Server,
        comptime key: awebo.permissions.Server.Enum,
    ) bool {
        switch (user.power) {
            .banned => return false,
            .admin, .owner => return true,
            .user, .moderator => {},
        }

        if (server.qs.select_permission.run(@src(), server.db.*, .{
            .user = user.id,
            .kind = .server,
            .key = key,
        })) |r| {
            log.debug("found {t} perm for user '{s}': {}", .{
                key, user.handle, r.get(.value),
            });
            return r.get(.value);
        } else {
            const default_perms: awebo.permissions.Server = .{};
            return @field(default_perms, @tagName(key));
        }
    }
};

const PendingUdpPacket = struct {
    buf: *[1280]u8,
    len: usize,
    dest: Destination,

    const Destination = struct {
        channel: proto.channel.Id,
        exclude: ?proto.client.Id,
        only_watching: ?proto.media.StreamId,
    };
};
fn udpReceiveLoop(
    server: *Server,
    udp_socket: Io.net.Socket,
    pending_packets: *Io.Queue(PendingUdpPacket),
    available_buffers: *Io.Queue(*[1280]u8),
) (Io.Cancelable || Allocator.Error || error{UdpReceiveFail})!noreturn {
    const io = server.io;

    awebo.network_utils.setCurrentThreadRealtime(20);

    while (true) {
        const buf = available_buffers.getOne(io) catch |err| switch (err) {
            error.Closed => unreachable, // we never close this queue
            else => |e| return e,
        };
        const packet = udp_socket.receive(io, buf) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => {
                log.debug("udp socket error: '{t}'", .{err});
                return error.UdpReceiveFail;
            },
        };
        if (try processUdpPacket(server, &packet)) |forward_dest| {
            pending_packets.putOne(io, .{
                .buf = buf,
                .len = packet.data.len,
                .dest = forward_dest,
            }) catch |err| switch (err) {
                error.Closed => unreachable, // we never close this queue
                else => |e| return e,
            };
        } else {
            available_buffers.putOne(io, buf) catch |err| switch (err) {
                error.Closed => unreachable, // we never close this queue
                else => |e| return e,
            };
        }
    }
}
fn processUdpPacket(
    server: *Server,
    packet: *const Io.net.IncomingMessage,
) (Io.Cancelable || Allocator.Error)!?PendingUdpPacket.Destination {
    const io = server.io;

    if (packet.flags.trunc or packet.flags.errqueue) {
        media_log.debug("dropping bad udp packet: {any}", .{packet.flags});
        return null;
    }

    const header, const body = proto.media.Header.parse(packet.data) orelse {
        media_log.debug("not enough bytes to parse Header, ignoring", .{});
        return null;
    };

    try server.mutex.lock(io);
    defer server.mutex.unlock(io);

    const client = server.getClient(header.stream_id.client_id) orelse {
        media_log.debug("ignoring udp packet for unknown client", .{});
        return null;
    };

    // OpenStream packet
    if (header.sequence == 0) {
        if (@backingInt(header.stream_id.kind) != 0) {
            media_log.debug("dropping bad OpenStream packet", .{});
            return null;
        }

        const open_stream = proto.media.OpenPath.parse(body) orelse {
            media_log.debug("bad OpenStream packet, ignoring", .{});
            return null;
        };

        media_log.debug("new udp client: {f} {any}", .{ packet.from, open_stream });

        const channel_id: proto.channel.Id = switch (client.media_connection) {
            .inactive, .active => {
                media_log.debug("ignoring OpenStream for client without outstanding media connection request", .{});
                return null;
            },
            .starting => |starting| channel: {
                if (open_stream.nonce != starting.nonce) {
                    media_log.debug("ignoring OpenStream with incorrect nonce", .{});
                    return null;
                }
                break :channel starting.channel;
            },
        };
        const channel = server.getChannel(channel_id) orelse {
            media_log.debug("ignoring OpenStream for channel which no longer exists", .{});
            client.media_connection = .inactive;
            return null;
        };
        const voice_channel = switch (channel.per_kind) {
            .voice => |*voice| voice,
            .chat => {
                media_log.debug("ignoring OpenStream for channel which is no longer a voice channel", .{});
                client.media_connection = .inactive;
                return null;
            },
        };
        const prev_caller = voice_channel.callers_tail;
        client.media_connection = .{ .active = .{
            .channel = channel_id,
            .udp_address = packet.from,
            .video_share = .initFill(null),
            .prev_in_channel = prev_caller,
            .next_in_channel = null,
            .muted = false,
            .muted_server = false,
            .deafened = false,
        } };
        if (prev_caller) |prev_client_id| {
            assert(voice_channel.callers_head != null);
            const prev_client = server.getClient(prev_client_id).?;
            const prev_media_conn = &prev_client.media_connection.active;
            assert(prev_media_conn.channel == channel_id);
            assert(prev_media_conn.next_in_channel == null);
            prev_media_conn.next_in_channel = client.id;
        } else {
            assert(voice_channel.callers_head == null);
            voice_channel.callers_head = client.id;
        }
        voice_channel.callers_tail = client.id;

        log.info("client {} successfully initiated media connection", .{client.id});

        try server.sendTcpPacket(.all_clients, .{ .callers_update = .{
            .id = client.id,
            .action = .{ .join = .{
                .voice = channel_id,
                .muted = false,
                .muted_server = false,
                .deafened = false,
            } },
        } });

        return null;
    }

    const active_call = switch (client.media_connection) {
        .inactive, .starting => {
            media_log.debug("ignoring udp packet for client without active media connection request", .{});
            return null;
        },
        .active => |*active| active,
    };

    if (!packet.from.eql(&active_call.udp_address)) {
        media_log.debug("ignoring udp packet for client with a different remote address", .{});
        return null;
    }

    if ((header.sequence >> 31) > 0) {
        media_log.debug("ignoring udp packet with sequence greater than 1<<31", .{});
        return null;
    }

    switch (header.stream_id.kind) {
        .reserved => {
            media_log.debug("ignoring udp packet with bad stream kind", .{});
            return null;
        },
        .voice => {
            const voice, _ = proto.media.Voice.parse(body) orelse return null;
            if (false) media_log.debug("Voice({f} seq: {} restart: {})", .{
                header.stream_id.client_id,
                header.sequence,
                voice.restart,
            });
        },
        .screen => {
            const share = &(active_call.video_share.getPtr(.screen).* orelse {
                media_log.debug("ignoring udp packet for inactive screen share", .{});
                return null;
            });
            const video, _ = proto.media.Video.parse(body) orelse return null;
            share.stats.newChunk(header.stream_id, header.sequence, video.total_chunks);
            if (false) media_log.debug("Screen({f} seq: {} chunk: [{}/{}]{s})", .{
                header.stream_id.client_id,
                header.sequence,
                video.chunk_id,
                video.total_chunks,
                if (video.keyframe) "k" else "",
            });
        },
        .camera => {
            const share = &(active_call.video_share.getPtr(.camera).* orelse {
                media_log.debug("ignoring udp packet for inactive camera share", .{});
                return null;
            });
            const video, _ = proto.media.Video.parse(body) orelse return null;
            share.stats.newChunk(header.stream_id, header.sequence, video.total_chunks);
            if (false) media_log.debug("Camera({f} seq: {} chunk: [{}/{}]{s})", .{
                header.stream_id.client_id,
                header.sequence,
                video.chunk_id,
                video.total_chunks,
                if (video.keyframe) "k" else "",
            });
        },
    }

    // Propagate the packet to anyone watching the stream.
    return .{
        .channel = active_call.channel,
        .exclude = switch (options.echo) {
            true => null,
            false => client.id,
        },
        .only_watching = switch (header.stream_id.kind) {
            .voice => null,
            .camera, .screen, .reserved => header.stream_id,
        },
    };
}

fn udpSendLoop(
    server: *Server,
    udp_socket: Io.net.Socket,
    pending_packets: *Io.Queue(PendingUdpPacket),
    available_buffers: *Io.Queue(*[1280]u8),
) (Io.Cancelable || Allocator.Error)!noreturn {
    const io = server.io;
    const gpa = server.gpa;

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

    var recipient_buf: std.ArrayList(Io.net.IpAddress) = .empty;
    defer recipient_buf.deinit(gpa);

    var next_send_timestamp: Io.Timestamp = .now(io, .awake);

    while (true) {
        try Io.Timeout.sleep(.{ .deadline = next_send_timestamp.withClock(.awake) }, io);
        const pending = pending_packets.getOne(io) catch |err| switch (err) {
            error.Closed => unreachable, // we never close this queue
            else => |e| return e,
        };
        const after_client_interval: Io.Timestamp = .addDuration(
            .now(io, .awake),
            client_message_interval,
        );
        const after_server_interval = try broadcastUdpPacket(
            server,
            &recipient_buf,
            udp_socket,
            pending.dest,
            pending.buf[0..pending.len],
            server_message_interval,
        );
        available_buffers.putOne(io, pending.buf) catch |err| switch (err) {
            error.Closed => unreachable, // we never close this queue
            else => |e| return e,
        };
        next_send_timestamp = .fromNanoseconds(@max(
            after_client_interval.toNanoseconds(),
            after_server_interval.toNanoseconds(),
        ));
    }
}
fn broadcastUdpPacket(
    server: *Server,
    recipient_buf: *std.ArrayList(Io.net.IpAddress),
    udp: Io.net.Socket,
    packet_dest: PendingUdpPacket.Destination,
    packet_data: []const u8,
    server_message_interval: Io.Duration,
) (Allocator.Error || Io.Cancelable)!Io.Timestamp {
    const io = server.io;
    const gpa = server.gpa;

    recipient_buf.clearRetainingCapacity();

    find_recipients: {
        try server.mutex.lock(io);
        defer server.mutex.unlock(io);

        const channel = server.getChannel(packet_dest.channel) orelse {
            break :find_recipients;
        };
        var caller_it: ?proto.client.Id = switch (channel.per_kind) {
            .chat => break :find_recipients,
            .voice => |voice| voice.callers_head,
        };
        while (caller_it) |caller_client_id| {
            const caller_client = server.getClient(caller_client_id).?;
            const caller_media_conn = &caller_client.media_connection.active;
            assert(caller_media_conn.channel == packet_dest.channel);
            caller_it = caller_media_conn.next_in_channel;
            if (packet_dest.exclude) |exclude_client_id| {
                if (caller_client_id == exclude_client_id) {
                    continue;
                }
            }
            if (packet_dest.only_watching) |stream_id| {
                if (!server.stream_viewers.contains(.{
                    .stream = stream_id,
                    .viewer = caller_client_id,
                })) {
                    continue;
                }
            }
            try recipient_buf.append(gpa, caller_media_conn.udp_address);
        }
    }

    var next_send_timestamp: Io.Timestamp = .now(io, .awake);
    var recipient_index: usize = 0;

    while (recipient_index < recipient_buf.items.len) {
        var batch_buf: [32]Io.net.OutgoingMessage = undefined;
        const batch_len: usize = @min(batch_buf.len, recipient_buf.items.len - recipient_index);
        for (
            batch_buf[0..batch_len],
            recipient_buf.items[recipient_index..][0..batch_len],
        ) |*message, *dest_addr| {
            message.* = .{
                .address = dest_addr,
                .data_ptr = packet_data.ptr,
                .data_len = packet_data.len,
            };
        }
        recipient_index += batch_len;
        try Io.Timeout.sleep(.{ .deadline = next_send_timestamp.withClock(.awake) }, io);
        udp.sendMany(io, batch_buf[0..batch_len], .{}) catch |err| {
            log.err(
                "sendMany encountered error {t} while sending {} packets",
                .{ err, batch_len },
            );
        };
        next_send_timestamp = .addDuration(.now(io, .awake), .fromNanoseconds(
            server_message_interval.toNanoseconds() * batch_len,
        ));
    }

    return next_send_timestamp;
}

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = std.log.scoped(.server);
const media_log = std.log.scoped(.media);

const Client = @import("Client.zig");
const Message = @import("Message.zig");
const Settings = @import("Settings.zig");
const RateLimiter = @import("RateLimiter.zig");
const Queries = @import("Queries.zig");

const proto = @import("../proto.zig");
const awebo = @import("../awebo.zig");

const options = @import("options");
