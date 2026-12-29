const Client = @This();

id: proto.client.Id,
rate_limiter: RateLimiter,

last_pong_nonce: std.atomic.Value(u64),

tcp_write_buf_mutex: Io.Mutex,
tcp_write_buf_cond: Io.Condition,
tcp_write_buf: std.ArrayList(u8),
tcp_write_buf_oom: bool,

/// Buffers for the `extradata` of video streams this client is sharing. Allocated using `gpa`.
/// These are stored here instead of in `media_connection.active.video_share` both to simplify
/// lifetimes and to allow reusing the buffers if the client restarts a stream.
video_share_extradata_bufs: std.enums.EnumArray(proto.media.StreamKind.Video, []u8),
media_connection: union(enum) {
    inactive,
    starting: struct {
        channel: proto.channel.Id,
        nonce: u64,
    },
    active: struct {
        channel: proto.channel.Id,
        udp_address: Io.net.IpAddress,
        video_share: std.enums.EnumArray(
            proto.media.StreamKind.Video,
            ?struct {
                format: proto.media.Format,
                extradata_len: u32,
                stats: VideoStreamStats,
            },
        ),
        prev_in_channel: ?proto.client.Id,
        next_in_channel: ?proto.client.Id,
        muted: bool,
        muted_server: bool,
        deafened: bool,
    },
},

pub const VideoStreamStats = struct {
    const buffer_len = 64;
    const BufferIndex = @Int(.unsigned, std.math.log2(buffer_len));
    comptime {
        assert(std.math.isPowerOfTwo(buffer_len));
    }

    latest: struct { seq: u32, index: BufferIndex },
    buffer: [buffer_len]struct { total_chunks: u16, remaining_chunks: u16 },

    pub const init: VideoStreamStats = .{
        .latest = .{ .seq = 0, .index = 0 },
        .buffer = @splat(.{ .total_chunks = 0, .remaining_chunks = 0 }),
    };

    pub fn newChunk(stats: *VideoStreamStats, stream_id: proto.media.StreamId, seq: u32, num_chunks: u16) void {
        assert(seq != 0);
        if (num_chunks == 0) {
            media_log.warn("stream {f} seq {d} has zero chunks", .{ stream_id, seq });
            return;
        }
        if (seq <= stats.latest.seq -| buffer_len) {
            // chunk received too late to track
            media_log.warn("stream {f} seq {d} received late chunk", .{ stream_id, seq });
        } else if (seq <= stats.latest.seq) {
            // seq is currently being tracked
            const index: BufferIndex = stats.latest.index -%
                @as(BufferIndex, @truncate(stats.latest.seq)) +%
                @as(BufferIndex, @truncate(seq));

            if (stats.buffer[index].total_chunks == 0) {
                stats.buffer[index] = .{
                    .total_chunks = num_chunks,
                    .remaining_chunks = num_chunks,
                };
            } else if (stats.buffer[index].remaining_chunks == 0) {
                media_log.warn("stream {f} seq {d} received unexpected chunk", .{ stream_id, seq });
            }

            if (stats.buffer[index].total_chunks != num_chunks) {
                const prev_num_chunks = stats.buffer[index].total_chunks;
                media_log.warn(
                    "stream {f} seq {d} has conflicting chunk count values {d} and {d}",
                    .{ stream_id, seq, prev_num_chunks, num_chunks },
                );
                stats.buffer[index].total_chunks = @max(prev_num_chunks, num_chunks);
            }
            stats.buffer[index].remaining_chunks -|= 1;
        } else if (stats.latest.seq == 0) {
            // the stream just started; advance to initial seq without any warnings. we advance to a
            // minimum of `seq == buffer_len` so that there aren't buffer entries corresponding to
            // underflowed seq values.
            assert(stats.latest.index == 0);
            stats.latest.seq = @max(seq, buffer_len);
            stats.latest.index = @intCast(stats.latest.seq - seq);
            stats.buffer[0] = .{
                .total_chunks = num_chunks,
                .remaining_chunks = num_chunks - 1,
            };
        } else {
            // seq is newer than `stats.latest.seq`; advance the buffer
            const n_advance = @min(seq - stats.latest.seq, buffer_len);
            for (1..n_advance + 1) |offset| stats.retire(stream_id, offset);
            const index: BufferIndex = stats.latest.index +% @as(BufferIndex, @truncate(n_advance));
            stats.buffer[index] = .{
                .total_chunks = num_chunks,
                .remaining_chunks = num_chunks - 1,
            };
            stats.latest = .{ .seq = seq, .index = index };
        }
    }
    fn retire(stats: *VideoStreamStats, stream_id: proto.media.StreamId, offset: usize) void {
        assert(offset <= buffer_len);
        const index: BufferIndex = stats.latest.index +% @as(BufferIndex, @truncate(offset));
        const seq: u32 = stats.latest.seq -% @as(u32, buffer_len) +% @as(u32, @truncate(offset));
        if (stats.buffer[index].total_chunks == 0) {
            media_log.warn("stream {f} seq {d} lost all chunks", .{ stream_id, seq });
        } else if (stats.buffer[index].remaining_chunks != 0) {
            media_log.warn("stream {f} seq {d} lost {d}/{d} chunks", .{
                stream_id,
                seq,
                stats.buffer[index].remaining_chunks,
                stats.buffer[index].total_chunks,
            });
        }
        stats.buffer[index] = .{ .remaining_chunks = 0, .total_chunks = 0 };
    }
};

/// Only frees memory; the caller is responsible for removing the client from the `Server` if
/// necessary and terminating their connection.
pub fn deinit(client: *Client, gpa: Allocator) void {
    client.tcp_write_buf.deinit(gpa);
    for (&client.video_share_extradata_bufs.values) |buf| {
        gpa.free(buf);
    }
}

pub const TcpReadLoopError = Io.Cancelable || Allocator.Error || Io.Reader.Error || error{ InvalidPacket, TcpRateLimit };
pub const TcpWriteLoopError = Io.Cancelable || Allocator.Error || Io.Writer.Error;

pub fn tcpReadLoop(
    client: *Client,
    server: *Server,
    reader: *Io.Reader,
) TcpReadLoopError!noreturn {
    const gpa = server.gpa;
    const io = server.io;

    net_log.info("starting packet read loop for client {f}", .{client.id});
    defer net_log.info("terminating packet read loop for client {f}", .{client.id});

    var packet_arena: std.heap.ArenaAllocator = .init(gpa);
    defer packet_arena.deinit();

    var tcp_rate_limiter: RateLimiter = .init(io, .tcp_message);

    while (true) {
        _ = packet_arena.reset(.{ .retain_with_limit = 1_000_000 });

        // Wait for a packet to start
        _ = try reader.peekByte();

        tcp_rate_limiter.takeToken(io, .tcp_message) catch |err| switch (err) {
            error.RateLimit => return error.TcpRateLimit,
        };

        const packet: proto.client.Packet = try .read(packet_arena.allocator(), reader);

        net_log.debug("received '{t}' packet from client {f}", .{ packet, client.id });
        try server.mutex.lock(io);
        defer server.mutex.unlock(io);

        client.rate_limiter.takeToken(server.io, .user_action) catch {
            log.debug("client {} exceeded action rate limit", .{client.id});
            try server.sendTcpPacket(.{ .client = client }, .{ .client_request_reply = .{
                .request_tag = packet,
                .origin = switch (packet) {
                    inline .call_join,
                    .call_share_begin,
                    .call_share_watch,
                    .chat_history_get,
                    .chat_message_send,
                    .channel_create,
                    .search_messages,
                    => |x| x.origin,
                    else => 0,
                },
                .result = .rate_limit,
            } });
            continue;
        };

        switch (packet) {
            .authenticate => {
                log.warn("ignoring unexpected 'authenticate' packet from client {}", .{client.id});
                continue;
            },
            .invite_info => @panic("TODO: invite_info"),
            .sign_up => @panic("TODO: sign_up"),

            .pong => |*pong| {
                net_log.debug("received pong (nonce={d}) from client {f}", .{ pong.nonce, client.id });
                client.last_pong_nonce.store(pong.nonce, .monotonic);
            },

            // zig fmt: off
            .call_join          => |*p| try client.handlePacketCallJoin        (server, p),
            .call_update        => |*p| try client.handlePacketCallUpdate      (server, p),
            .call_share_begin   => |*p| try client.handlePacketCallShareBegin  (server, p),
            .call_share_end     => |*p| try client.handlePacketCallShareEnd    (server, p),
            .call_share_watch   => |*p| try client.handlePacketCallShareWatch  (server, p),
            .call_leave         =>      try client.handlePacketCallLeave       (server),
            .chat_history_get   => |*p| try client.handlePacketChatHistoryGet  (server, p),
            .chat_typing_notify => |*p| try client.handlePacketChatTypingNotify(server, p),
            .chat_message_send  => |*p| try client.handlePacketChatMessageSend (server, p),
            .channel_create     => |*p| try client.handlePacketChannelCreate   (server, p),
            .search_messages    => |*p| try client.handlePacketSearchMessages  (server, p),
            // zig fmt: on
        }
    }
}

pub fn tcpWriteLoop(
    client: *Client,
    server: *Server,
    writer: *Io.Writer,
) TcpWriteLoopError!noreturn {
    const gpa = server.gpa;
    const io = server.io;

    net_log.info("starting packet write loop for client {f}", .{client.id});
    defer net_log.info("terminating packet write loop for client {f}", .{client.id});

    var owned_buf: std.ArrayList(u8) = .empty;
    defer owned_buf.deinit(gpa);

    while (true) {
        assert(owned_buf.items.len == 0);
        {
            try client.tcp_write_buf_mutex.lock(io);
            defer client.tcp_write_buf_mutex.unlock(io);
            while (true) {
                if (client.tcp_write_buf_oom) return error.OutOfMemory;
                if (client.tcp_write_buf.items.len != 0) break;
                try client.tcp_write_buf_cond.wait(io, &client.tcp_write_buf_mutex);
            }
            std.mem.swap(std.ArrayList(u8), &client.tcp_write_buf, &owned_buf);
        }
        assert(owned_buf.items.len > 0);
        net_log.debug("sending {d} bytes to client {f}", .{ owned_buf.items.len, client.id });
        try writer.writeAll(owned_buf.items);
        try writer.flush();
        owned_buf.clearRetainingCapacity();
    }
}

pub fn pingLoop(
    client: *Client,
    server: *Server,
) (Io.Cancelable || error{ClientUnresponsive})!noreturn {
    const io = server.io;

    net_log.info("starting ping loop for client {f}", .{client.id});
    defer net_log.info("terminating ping loop for client {f}", .{client.id});

    while (true) {
        var nonce: u64 = undefined;
        io.random(@ptrCast(&nonce));
        {
            try server.mutex.lock(io);
            server.mutex.unlock(io);
            try server.sendTcpPacket(.{ .client = client }, .{ .ping = .{
                .nonce = nonce,
            } });
        }
        net_log.debug("sent ping (nonce={d}) to client {f}", .{ nonce, client.id });
        try io.sleep(.fromSeconds(10), .awake);
        if (client.last_pong_nonce.load(.monotonic) != nonce) {
            net_log.err("client {f} did not return ping (nonce={d})", .{ client.id, nonce });
            return error.ClientUnresponsive;
        }
        net_log.debug("ping (nonce={d}) returned on time", .{nonce});
    }
}

pub fn tcpWrite(
    client: *Client,
    server: *Server,
    bytes: []const u8,
) Io.Cancelable!void {
    const gpa = server.gpa;
    const io = server.io;
    try client.tcp_write_buf_mutex.lock(io);
    defer client.tcp_write_buf_mutex.unlock(io);
    if (client.tcp_write_buf.appendSlice(gpa, bytes)) {
        net_log.debug("buffered {d} bytes for client {f}", .{ bytes.len, client.id });
    } else |err| switch (err) {
        error.OutOfMemory => {
            net_log.err("out of memory trying to buffer {d} bytes for client {f}", .{ bytes.len, client.id });
            // This flag communicates the OOM to `tcpWriteLoop` so that it exits.
            client.tcp_write_buf_oom = true;
            // Even in this case we need to signal the condition, so don't `return` here!
        },
    }
    // Wake up `tcpWriteLoop`!
    client.tcp_write_buf_cond.signal(io);
}

const HandlePacketError = Allocator.Error || Io.Cancelable;

fn handlePacketCallJoin(
    client: *Client,
    server: *Server,
    packet: *const proto.client.CallJoin,
) HandlePacketError!void {
    const channel = server.getChannel(packet.voice) orelse {
        log.warn("ignoring call_join from client {} for non-existent channel", .{client.id});
        return;
    };
    switch (channel.per_kind) {
        .chat => {
            log.warn("ignoring call_join from client {} for text channel", .{client.id});
            return;
        },
        .voice => {},
    }

    try client.leaveAnyActiveCall(server);
    assert(client.media_connection == .inactive);

    var nonce: u64 = undefined;
    server.io.random(@ptrCast(&nonce));

    client.media_connection = .{ .starting = .{
        .channel = packet.voice,
        .nonce = nonce,
    } };

    try server.sendTcpPacket(.{ .client = client }, .{ .media_connection_details = .{
        .voice = packet.voice,
        .nonce = nonce,
    } });
}

fn handlePacketCallLeave(
    client: *Client,
    server: *Server,
) HandlePacketError!void {
    try client.leaveAnyActiveCall(server);
    assert(client.media_connection == .inactive);
}

fn handlePacketCallUpdate(
    client: *Client,
    server: *Server,
    packet: *const proto.client.CallUpdate,
) HandlePacketError!void {
    if (client.media_connection != .active) {
        log.warn("ignoring call_update from client {} who is not in a call", .{client.id});
        return;
    }

    client.media_connection.active.muted = packet.muted;
    client.media_connection.active.deafened = packet.deafened;

    try server.sendTcpPacket(.all_clients, .{ .callers_update = .{
        .id = client.id,
        .action = .{ .audio = .{
            .muted = client.media_connection.active.muted,
            .muted_server = client.media_connection.active.muted_server,
            .deafened = client.media_connection.active.deafened,
        } },
    } });
}

fn handlePacketCallShareBegin(
    client: *Client,
    server: *Server,
    packet: *const proto.client.CallShareBegin,
) HandlePacketError!void {
    const gpa = server.gpa;

    if (client.media_connection != .active) {
        log.warn("ignoring call_share_begin from client {} who is not in a call", .{client.id});
        return;
    }

    const share = client.media_connection.active.video_share.getPtr(packet.kind);
    const extradata_buf = client.video_share_extradata_bufs.getPtr(packet.kind);

    if (share.* != null) {
        log.warn("ignoring call_share_begin from client {} while the share is already active", .{client.id});
        return;
    }

    if (extradata_buf.*.len < packet.extradata.len) {
        extradata_buf.* = try gpa.realloc(extradata_buf.*, packet.extradata.len);
    }
    @memcpy(extradata_buf.*[0..packet.extradata.len], packet.extradata);
    share.* = .{
        .format = packet.format,
        .extradata_len = @intCast(packet.extradata.len),
        .stats = .init,
    };

    try server.sendTcpPacket(.all_clients, .{ .callers_update = .{
        .id = client.id,
        .action = .{ .share_begin = .{
            .kind = packet.kind,
            .format = packet.format,
        } },
    } });
}

fn handlePacketCallShareEnd(
    client: *Client,
    server: *Server,
    packet: *const proto.client.CallShareEnd,
) HandlePacketError!void {
    if (client.media_connection != .active) {
        log.warn("ignoring call_share_end from client {} who is not in a call", .{client.id});
        return;
    }

    const channel_id = client.media_connection.active.channel;
    const share = client.media_connection.active.video_share.getPtr(packet.kind);

    if (share.* == null) {
        log.warn("ignoring call_share_end from client {} while the share is already not active", .{client.id});
        return;
    }

    share.* = null;

    server.removeViewersOfStream(channel_id, .{
        .client_id = client.id,
        .kind = packet.kind.toStreamKind(),
    });

    try server.sendTcpPacket(.all_clients, .{ .callers_update = .{
        .id = client.id,
        .action = .{ .share_end = packet.kind },
    } });
}

fn handlePacketCallShareWatch(
    client: *Client,
    server: *Server,
    packet: *const proto.client.CallShareWatch,
) HandlePacketError!void {
    const gpa = server.gpa;

    if (client.media_connection != .active) {
        log.warn("ignoring call_share_watch from client {} not in any call", .{client.id});
        return;
    }
    const video_kind: proto.media.StreamKind.Video = switch (packet.stream.kind) {
        .voice, .reserved => {
            log.warn("ignoring call_share_watch from client {} for invalid stream kind", .{client.id});
            return;
        },
        .camera => .camera,
        .screen => .screen,
    };

    const channel_id = client.media_connection.active.channel;
    const sharing_client = server.getClient(packet.stream.client_id) orelse {
        log.warn("ignoring call_share_watch from client {} for non-existent stream", .{client.id});
        return;
    };
    if (sharing_client.media_connection != .active) {
        log.warn("ignoring call_share_watch from client {} for non-existent stream", .{client.id});
        return;
    }
    const stream = sharing_client.media_connection.active.video_share.get(video_kind) orelse {
        log.warn("ignoring call_share_watch from client {} for non-existent stream", .{client.id});
        return;
    };
    if (sharing_client.media_connection.active.channel != channel_id) {
        log.warn("ignoring call_share_watch from client {} for stream in a different channel", .{client.id});
        return;
    }

    switch (packet.action) {
        .join => {
            const gop = try server.stream_viewers.getOrPut(gpa, .{
                .stream = packet.stream,
                .viewer = client.id,
            });
            if (gop.found_existing) {
                log.warn("ignoring call_share_watch(join) from client {} for stream they are already watching", .{client.id});
                return;
            }
            const extradata_overlong = sharing_client.video_share_extradata_bufs.get(video_kind);
            const extradata: []const u8 = extradata_overlong[0..stream.extradata_len];
            try server.sendTcpPacket(.{ .client = client }, .{ .callers_update = .{
                .id = client.id,
                .action = .{ .share_self_start_watching = .{
                    .stream_id = packet.stream,
                    .format = stream.format,
                    .extradata = extradata,
                } },
            } });
            try server.sendTcpPacket(.{ .all_clients_except = client }, .{ .callers_update = .{
                .id = client.id,
                .action = .{ .share_start_watching = packet.stream },
            } });
        },
        .leave => {
            if (!server.stream_viewers.swapRemove(.{
                .stream = packet.stream,
                .viewer = client.id,
            })) {
                log.warn("ignoring call_share_watch(leave) from client {} for stream they are already not watching", .{client.id});
                return;
            }
            try server.sendTcpPacket(.all_clients, .{ .callers_update = .{
                .id = client.id,
                .action = .{ .share_stop_watching = packet.stream },
            } });
        },
    }
}

fn handlePacketChatTypingNotify(
    client: *Client,
    server: *Server,
    packet: *const proto.client.ChatTypingNotify,
) HandlePacketError!void {
    if (server.getChannel(packet.channel) == null) {
        log.warn("ignoring chat_typing_notify from client {} for non-existent channel", .{client.id});
        return;
    }
    try server.sendTcpPacket(.all_clients, .{ .chat_typing = .{
        .uid = client.id.user_id,
        .channel = packet.channel,
    } });
}

fn handlePacketChatHistoryGet(
    client: *Client,
    server: *Server,
    packet: *const proto.client.ChatHistoryGet,
) HandlePacketError!void {
    const gpa = server.gpa;

    if (server.getChannel(packet.chat_channel) == null) {
        try server.sendTcpPacket(.{ .client = client }, .{ .client_request_reply = .{
            .request_tag = .chat_history_get,
            .origin = packet.origin,
            .result = .{ .err = .{ .code = @backingInt(proto.client.ChatHistoryGet.Error.unknown_channel) } },
        } });
        log.warn("ignoring chat_history_get from client {} for non-existent channel", .{client.id});
        return;
    }

    var string_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer string_arena_state.deinit();
    const string_arena = string_arena_state.allocator();

    var messages: std.ArrayList(proto.message.Update) = .empty;
    defer messages.deinit(gpa);

    switch (packet.direction) {
        .older => {
            var rs = server.qs.select_chat_history.run(@src(), server.db.*, .{
                .channel = packet.chat_channel,
                .below_uid = @fromBackingInt(@backingInt(packet.from_uid) +| 1),
                .limit = Message.Window.window_size,
            });
            while (rs.next()) |r| {
                try messages.append(gpa, .{
                    .id = r.get(.uid),
                    .origin = r.get(.origin),
                    .created = r.get(.created),
                    .update_uid = r.get(.update_uid),
                    .kind = r.get(.kind).toProto().?,
                    .author = r.get(.author),
                    .text = try r.text(string_arena, .body),
                });
            }
        },
        .newer => {
            var rs = server.qs.select_chat_present.run(@src(), server.db.*, .{
                .channel = packet.chat_channel,
                .above_uid = @fromBackingInt(@backingInt(packet.from_uid) -| 1),
                .limit = Message.Window.window_size,
            });
            while (rs.next()) |r| {
                try messages.append(gpa, .{
                    .id = r.get(.uid),
                    .origin = r.get(.origin),
                    .created = r.get(.created),
                    .update_uid = r.get(.update_uid),
                    .kind = r.get(.kind).toProto().?,
                    .author = r.get(.author),
                    .text = try r.text(string_arena, .body),
                });
            }
        },
    }

    try server.sendTcpPacket(.{ .client = client }, .{ .chat_history = .{
        .channel = packet.chat_channel,
        .origin = packet.origin,
        .history = messages.items,
    } });
}

fn handlePacketChatMessageSend(
    client: *Client,
    server: *Server,
    packet: *const proto.client.ChatMessageSend,
) HandlePacketError!void {
    const gpa = server.gpa;

    const channel = server.getChannel(packet.channel) orelse {
        try server.sendTcpPacket(.{ .client = client }, .{ .client_request_reply = .{
            .request_tag = .chat_message_send,
            .origin = packet.origin,
            .result = .{ .err = .{ .code = @backingInt(proto.client.ChatMessageSend.Error.unknown_channel) } },
        } });
        return;
    };

    if (channel.per_kind != .chat) {
        try server.sendTcpPacket(.{ .client = client }, .{ .client_request_reply = .{
            .request_tag = .chat_message_send,
            .origin = packet.origin,
            .result = .{ .err = .{ .code = @backingInt(proto.client.ChatMessageSend.Error.unknown_channel) } },
        } });
        return;
    }

    const new_id = server.uid_gen.new(proto.message.Id);
    const new_created: proto.Date = .now(server.io, server.settings.epoch);

    try channel.per_kind.chat.messages.pushNew(gpa, .{
        .id = new_id,
        .origin = packet.origin,
        .created = new_created,
        .update_uid = null,
        .kind = .chat,
        .author = client.id.user_id,
        .text = try gpa.dupe(u8, packet.text),
    });
    server.cqs.insert_message.run(@src(), server.db.*, .{
        .uid = new_id,
        .origin = packet.origin,
        .created = new_created,
        .update_uid = null,
        .channel = packet.channel,
        .kind = .chat,
        .author = client.id.user_id,
        .body = packet.text,
    });
    try server.sendTcpPacket(.all_clients, .{ .chat_message_new = .{
        .origin = packet.origin,
        .channel = packet.channel,
        .msg = .{
            .id = new_id,
            .origin = packet.origin,
            .created = new_created,
            .update_uid = null,
            .kind = .chat,
            .author = client.id.user_id,
            .text = packet.text,
        },
    } });
    log.info("inserted new message {} from {}", .{ new_id, client.id });
}

fn handlePacketChannelCreate(
    client: *Client,
    server: *Server,
    packet: *const proto.client.ChannelCreate,
) HandlePacketError!void {
    if (packet.kind != .chat) @panic("TODO create non-chat channel");

    if (server.channelNameExists(packet.name)) {
        try server.sendTcpPacket(.{ .client = client }, .{ .client_request_reply = .{
            .request_tag = .channel_create,
            .origin = packet.origin,
            .result = .{ .err = .{ .code = @backingInt(proto.client.ChannelCreate.Error.name_taken) } },
        } });
        return;
    }

    const update_uid = server.uid_gen.new(proto.Uid);
    const channel_id = server.cqs.insert_channel.runReturning(@src(), server.db.*, .id, .{
        .update_uid = update_uid,
        .sort = 0,
        .name = packet.name,
        .kind = packet.kind,
        .privacy = .private,
    });
    server.addChannel(.{
        .id = channel_id,
        .name = packet.name,
        .update_uid = update_uid,
        .privacy = .private,
        .kind = packet.kind,
    }) catch |err| switch (err) {
        error.DuplicateChannelId => @panic("database query created duplicate channel id"),
        error.DuplicateChannelName => unreachable, // we checked `channelNameExists` just above
        else => |e| return e,
    };

    try server.sendTcpPacket(.{ .client = client }, .{ .client_request_reply = .{
        .request_tag = .channel_create,
        .origin = packet.origin,
        .result = .ok,
    } });

    try server.sendTcpPacket(.all_clients, .{ .channel_update = .{
        .id = channel_id,
        .update_uid = update_uid,
        .name = packet.name,
        .privacy = .private,
        .kind = packet.kind,
    } });

    log.info("created new channel {} ({q})", .{ channel_id, packet.name });
}

fn handlePacketSearchMessages(
    client: *Client,
    server: *Server,
    packet: *const proto.client.SearchMessages,
) HandlePacketError!void {
    const gpa = server.gpa;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var results: std.ArrayList(proto.server.SearchMessagesReply.Result) = .empty;
    defer results.deinit(gpa);

    var rows = server.qs.search_messages.run(@src(), server.db.*, .{
        .query = packet.query,
    });
    while (rows.next()) |row| {
        try results.append(gpa, .{
            .channel = row.get(.channel),
            .preview = .{
                .id = row.get(.message_id),
                .origin = row.get(.message_origin),
                .created = row.get(.message_created),
                .update_uid = row.get(.message_update_uid),
                .kind = .chat,
                .author = row.get(.message_author),
                .text = try row.text(arena, .message_hl_text),
            },
        });
    }

    try server.sendTcpPacket(.{ .client = client }, .{ .search_messages_reply = .{
        .origin = packet.origin,
        .results = results.items,
    } });
}

pub fn leaveAnyActiveCall(client: *Client, server: *Server) Io.Cancelable!void {
    switch (client.media_connection) {
        .inactive => {},
        .starting => client.media_connection = .inactive,
        .active => |media_conn| {
            client.media_connection = .inactive;

            const channel_id = media_conn.channel;
            const channel = server.getChannel(channel_id).?;

            if (media_conn.prev_in_channel) |prev_client_id| {
                const prev_client = server.getClient(prev_client_id).?;
                const prev_media_conn = &prev_client.media_connection.active;
                assert(prev_media_conn.channel == channel_id);
                assert(prev_media_conn.next_in_channel.? == client.id);
                prev_media_conn.next_in_channel = media_conn.next_in_channel;
            } else {
                assert(channel.per_kind.voice.callers_head.? == client.id);
                channel.per_kind.voice.callers_head = media_conn.next_in_channel;
            }

            if (media_conn.next_in_channel) |next_client_id| {
                const next_client = server.getClient(next_client_id).?;
                const next_media_conn = &next_client.media_connection.active;
                assert(next_media_conn.channel == channel_id);
                assert(next_media_conn.prev_in_channel.? == client.id);
                next_media_conn.prev_in_channel = media_conn.prev_in_channel;
            } else {
                assert(channel.per_kind.voice.callers_tail.? == client.id);
                channel.per_kind.voice.callers_tail = media_conn.prev_in_channel;
            }

            if (media_conn.video_share.get(.camera) != null) {
                server.removeViewersOfStream(channel_id, .{ .client_id = client.id, .kind = .camera });
            }
            if (media_conn.video_share.get(.screen) != null) {
                server.removeViewersOfStream(channel_id, .{ .client_id = client.id, .kind = .screen });
            }

            // If the removed client was watching the streams of any *other* callers, stop them.
            // This is basically the opposite of the `removeViewersOfStream` calls above.
            var caller_it: ?proto.client.Id = channel.per_kind.voice.callers_head;
            while (caller_it) |caller_client_id| {
                const caller_client = server.getClient(caller_client_id).?;
                const caller_media_conn = &caller_client.media_connection.active;
                assert(caller_media_conn.channel == channel_id);
                caller_it = caller_media_conn.next_in_channel;
                if (caller_media_conn.video_share.get(.camera) != null) {
                    _ = server.stream_viewers.swapRemove(.{
                        .stream = .{ .client_id = caller_client_id, .kind = .camera },
                        .viewer = client.id,
                    });
                }
                if (caller_media_conn.video_share.get(.screen) != null) {
                    _ = server.stream_viewers.swapRemove(.{
                        .stream = .{ .client_id = caller_client_id, .kind = .screen },
                        .viewer = client.id,
                    });
                }
            }

            try server.sendTcpPacket(.all_clients, .{ .callers_update = .{
                .id = client.id,
                .action = .leave,
            } });
        },
    }
}

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = std.log.scoped(.client);
const net_log = std.log.scoped(.network);
const media_log = std.log.scoped(.media);

const RateLimiter = @import("RateLimiter.zig");
const Message = @import("Message.zig");
const Server = @import("Server.zig");

const proto = @import("../proto.zig");
