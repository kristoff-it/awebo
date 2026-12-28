const Host = @This();

pub const Id = enum(u32) { _ };

/// Contains the memory for all strings in `Host`, `Channel`, and `User`.
string_arena: std.heap.ArenaAllocator.State,

/// Set to `true` when the user first creates a host, when we are attempting to connect to it for
/// the first time. In this state, the host will not be saved to the config file, and is not visible
/// to the user in the UI.
///
/// If the connection succeeds, we will clear this flag and save the host to the config file.
///
/// If the connection fails, we will immediately delete the host and populate `core.host_add_error`.
initial_connection: bool,

db: Database,
qs: Database.CommonQueries,

address: []const u8,
username: []const u8,
password: []const u8,

network_manager: ?Io.Future(Io.Cancelable!noreturn),
connection: Connection,

max_uid: proto.Uid,

name: []const u8,
logo: []const u8,
epoch: i64,

active_channel: ?proto.channel.Id,
last_sent_typing: ?u64,

// TODO: this representation leaks memory in `pending_message_bytes` until there are no pending
// messages; if the user were to have at least one pending message at all times, the buffer would
// grow without bound. We should probably avoid that. One possible strategy would be to use a ring
// buffer for the pending messages and the message bytes, although that has the disadvantage that
// it could split a message's string in half.
pending_messages: std.array_hash_map.Auto(proto.client.OriginId, struct {
    channel: proto.channel.Id,
    user_id: proto.user.Id,
    bytes_start: usize,
    /// When the server saves the message to the channel and sends it back to us (alongside all
    /// other clients), we will set this field to 0 and decrement `pending_messages_len`. When all
    /// items in `pending_messages` are completed (i.e. `pending_messages_len` drops to 0), we will
    /// clear `pending_messages` and `pending_message_bytes`.
    bytes_len: usize,
}),
pending_message_bytes: std.ArrayList(u8),
pending_messages_len: u32,

channels: std.ArrayList(Channel),
users: std.ArrayList(User),
/// Accessed with `Channel.IdAdapter`.
channels_by_id: std.array_hash_map.Auto(void, void),
/// Accessed with `User.IdAdapter`.
users_by_id: std.array_hash_map.Auto(void, void),

stream_viewers: std.array_hash_map.Auto(struct {
    stream: proto.media.StreamId,
    viewer: proto.client.Id,
}, void),

pub const Connection = union(enum) {
    /// A connection attempt is in progress.
    attempting,
    /// The previous connection attempt failed.
    failed: struct {
        reason: FailureReason,
        retry_at: u64,
    },
    /// We are connected to the host.
    active: struct {
        conn: *Core.network.HostConnection,
        client_id: proto.client.Id,
        synced: bool,
    },

    pub const FailureReason = enum {
        bad_address,
        unknown_host,
        network,
        protocol,
        auth,
        pub fn message(r: FailureReason) []const u8 {
            return switch (r) {
                .bad_address => "invalid address",
                .unknown_host => "unknown host name",
                .network => "network error",
                .protocol => "protocol error",
                .auth => "bad credentials",
            };
        }
    };
};

pub const Channel = struct {
    id: proto.channel.Id,
    update_uid: proto.Uid,
    privacy: proto.channel.Privacy,
    name: []const u8,
    per_kind: union(proto.channel.Kind) {
        chat: Chat,
        voice: Voice,
    },
    pub const Chat = struct {
        /// Core has pushed new messages in chat.messages,
        /// UI should set this to false when those messages
        /// have been rendered.
        new_messages: bool,
        /// Newest message in the message buffer before we switched to another
        /// channel. Used to restore scroll state when switching back.
        /// Defaults to maxint to guarantee that the query loads newest messages
        /// when showing the channel for the first time.
        last_newest: proto.Uid,
        loaded_all_old_messages: bool,
        loaded_all_new_messages: bool,
        waiting_for_history: bool,
        /// UI-managed resource that keeps track of any other scrolling state,
        /// for example the precise pixel offset that we're scrolled at.
        scroll_info: ?@import("dvui").ScrollInfo,

        /// Head of a linked list of all users currently typing in this channel.
        first_typing: ?proto.user.Id,
        /// Tail of a linked list of all users currently typing in this channel.
        last_typing: ?proto.user.Id,

        const init: Chat = .{
            .new_messages = false,
            .last_newest = .max,
            .loaded_all_old_messages = false,
            .loaded_all_new_messages = false,
            .waiting_for_history = false,
            .scroll_info = null,

            .first_typing = null,
            .last_typing = null,
        };
    };
    pub const Voice = struct {
        /// Head of a linked list of all clients in this call.
        first_caller: ?proto.client.Id,
        /// Tail of a linked list of all clients in this call.
        last_caller: ?proto.client.Id,

        const init: Voice = .{
            .first_caller = null,
            .last_caller = null,
        };
    };
    const IdAdapter = struct {
        host: *const Host,
        pub fn eql(ctx: Channel.IdAdapter, lhs_key: proto.channel.Id, _: void, rhs_index: usize) bool {
            const rhs_key = ctx.host.channels.items[rhs_index].id;
            return lhs_key == rhs_key;
        }
        pub fn hash(ctx: Channel.IdAdapter, key: proto.channel.Id) u32 {
            _ = ctx;
            return @truncate(std.hash.Wyhash.hash(0, @ptrCast(&key)));
        }
    };
};

pub const User = struct {
    id: proto.user.Id,
    created: proto.Date,
    update_uid: proto.Uid,
    invited_by: ?proto.user.Id,
    power: proto.user.Power,
    handle: []const u8,
    display_name: []const u8,
    avatar: []const u8,

    active_call: ?ActiveCall,
    typing: ?Typing,

    pub const ActiveCall = struct {
        client_slot: proto.client.Slot,
        channel: proto.channel.Id,
        muted: bool,
        muted_server: bool,
        deafened: bool,
        sharing_screen: ?proto.media.Format,
        sharing_camera: ?proto.media.Format,

        /// Next client in a linked list of all clients in this call.
        next_caller: ?proto.client.Id,
        /// Previous client in a linked list of all clients in this call.
        prev_caller: ?proto.client.Id,
    };
    pub const Typing = struct {
        channel: proto.channel.Id,
        when: u64,
        /// Next user in a linked list of all users typing in this channel.
        next_typing: ?proto.user.Id,
        /// Previous user in a linked list of all users typing in this channel.
        prev_typing: ?proto.user.Id,
    };
    const IdAdapter = struct {
        host: *const Host,
        pub fn eql(ctx: User.IdAdapter, lhs_key: proto.user.Id, _: void, rhs_index: usize) bool {
            const rhs_key = ctx.host.users.items[rhs_index].id;
            return lhs_key == rhs_key;
        }
        pub fn hash(ctx: User.IdAdapter, key: proto.user.Id) u32 {
            _ = ctx;
            return @truncate(std.hash.Wyhash.hash(0, @ptrCast(&key)));
        }
    };
};

pub const AddressAdapter = struct {
    hosts: []const Host,
    pub fn eql(ctx: Host.AddressAdapter, lhs_key: []const u8, _: void, rhs_index: usize) bool {
        const rhs_key = ctx.hosts[rhs_index].address;
        return std.mem.eql(u8, lhs_key, rhs_key);
    }
    pub fn hash(ctx: Host.AddressAdapter, key: []const u8) u32 {
        _ = ctx;
        return @truncate(std.hash.Wyhash.hash(0, key));
    }
};

pub const InitOptions = struct {
    initial_connection: bool,
    address: []const u8,
    username: []const u8,
    password: []const u8,
};
pub fn init(core: *Core, opts: InitOptions) Allocator.Error!Host {
    const gpa = core.gpa;

    const db_path = try Core.persistence.hostDatabasePath(
        gpa,
        core.cache_path,
        opts.address,
    );
    defer gpa.free(db_path);

    const db: Database = .init(db_path, .create);
    errdefer db.close();

    const qs: Database.CommonQueries = db.initQueries(Database.CommonQueries);
    errdefer db.deinitQueries(Database.CommonQueries, &qs);

    var string_arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer string_arena.deinit();

    const address = try string_arena.allocator().dupe(u8, opts.address);
    const username = try string_arena.allocator().dupe(u8, opts.username);
    const password = try string_arena.allocator().dupe(u8, opts.password);

    return .{
        .string_arena = string_arena.state,
        .initial_connection = opts.initial_connection,
        .db = db,
        .qs = qs,
        .address = address,
        .username = username,
        .password = password,
        .network_manager = null,
        .connection = .attempting,
        .max_uid = .min,
        .name = "",
        .logo = "",
        .epoch = 0,
        .active_channel = null,
        .pending_messages = .empty,
        .pending_message_bytes = .empty,
        .pending_messages_len = 0,
        .last_sent_typing = null,
        .channels = .empty,
        .users = .empty,
        .channels_by_id = .empty,
        .users_by_id = .empty,
        .stream_viewers = .empty,
    };
}

pub fn deinit(host: *Host, core: *Core) void {
    const gpa = core.gpa;
    const io = core.io;
    if (host.network_manager) |*network_manager| {
        network_manager.cancel(io) catch {};
    }
    host.string_arena.promote(gpa).deinit();
    host.db.deinitQueries(Database.CommonQueries, &host.qs);
    host.db.close();
    host.pending_messages.deinit(gpa);
    host.pending_message_bytes.deinit(gpa);
    host.channels.deinit(gpa);
    host.users.deinit(gpa);
    host.channels_by_id.deinit(gpa);
    host.users_by_id.deinit(gpa);
    host.stream_viewers.deinit(gpa);
    host.* = undefined;
}

pub fn activeClientId(h: *Host) ?proto.client.Id {
    return switch (h.connection) {
        .attempting, .failed => null,
        .active => |*conn| conn.client_id,
    };
}

pub fn loadFromDatabase(host: *Host, gpa: Allocator) Allocator.Error!void {
    var string_arena_state = host.string_arena.promote(gpa);
    defer host.string_arena = string_arena_state.state;
    const string_arena = string_arena_state.allocator();

    if (host.qs.select_max_uid.run(@src(), host.db, .{})) |row| {
        host.max_uid = row.get(.max_uid);
    } else {
        host.max_uid = .min;
    }

    host.name = if (host.qs.select_host_kv.run(@src(), host.db, .{ .key = "name" })) |row| name: {
        break :name try row.text(string_arena, .value);
    } else name: {
        log.warn("missing host key \"name\", using placeholder value", .{});
        break :name "pineapple";
    };
    host.logo = if (host.qs.select_host_kv.run(@src(), host.db, .{ .key = "logo" })) |row| logo: {
        break :logo try row.text(string_arena, .value);
    } else logo: {
        log.warn("missing host key \"logo\", using placeholder value", .{});
        break :logo "";
    };
    host.epoch = if (host.qs.select_host_kv.run(@src(), host.db, .{ .key = "epoch" })) |row| epoch: {
        break :epoch row.getAs(i64, .value);
    } else epoch: {
        log.warn("missing host key \"epoch\", using placeholder value", .{});
        break :epoch 0;
    };

    {
        host.channels.clearRetainingCapacity();
        host.channels_by_id.clearRetainingCapacity();
        const adapter: Channel.IdAdapter = .{ .host = host };
        var rows = host.qs.select_channels.run(@src(), host.db, .{});
        while (rows.next()) |row| {
            const gop = try host.channels_by_id.getOrPutAdapted(gpa, row.get(.id), adapter);
            if (gop.found_existing) {
                std.debug.panic("broken database: duplicate channel id {d}", .{row.get(.id)});
            }
            assert(gop.index == host.channels.items.len);
            try host.channels.append(gpa, .{
                .id = row.get(.id),
                .update_uid = row.get(.update_uid),
                .privacy = row.get(.privacy),
                .name = try row.text(string_arena, .name),
                .per_kind = switch (row.get(.kind)) {
                    .chat => .{ .chat = .init },
                    .voice => .{ .voice = .init },
                },
            });
        }
    }

    {
        host.users.clearRetainingCapacity();
        host.users_by_id.clearRetainingCapacity();
        const adapter: User.IdAdapter = .{ .host = host };
        var rows = host.qs.select_users.run(@src(), host.db, .{});
        while (rows.next()) |row| {
            const gop = try host.users_by_id.getOrPutAdapted(gpa, row.get(.id), adapter);
            if (gop.found_existing) {
                std.debug.panic("broken database: duplicate user id {d}", .{row.get(.id)});
            }
            assert(gop.index == host.users.items.len);
            try host.users.append(gpa, .{
                .id = row.get(.id),
                .created = row.get(.created),
                .update_uid = row.get(.update_uid),
                .invited_by = row.get(.invited_by),
                .power = row.get(.power),

                .handle = try row.text(string_arena, .handle),
                .display_name = try row.text(string_arena, .display_name),
                .avatar = try row.text(string_arena, .avatar),

                .active_call = null,
                .typing = null,
            });
        }
    }
}

pub fn sync(host: *Host, gpa: Allocator, delta: *const proto.server.HostSync) Allocator.Error!void {
    {
        var string_arena = host.string_arena.promote(gpa);
        defer host.string_arena = string_arena.state;
        host.name = try string_arena.allocator().dupe(u8, delta.name);
        host.logo = "";
        host.epoch = delta.epoch;
    }

    host.qs.upsert_host_kv.run(@src(), host.db, .{
        .key = "name",
        .value = .init(host.name),
    });
    host.qs.upsert_host_kv.run(@src(), host.db, .{
        .key = "logo",
        .value = .init(host.logo),
    });
    host.qs.upsert_host_kv.run(@src(), host.db, .{
        .key = "epoch",
        .value = .init(host.epoch),
    });

    host.clearCallers();

    for (delta.users) |*update| {
        try host.addOrUpdateUser(gpa, update);
    }

    for (delta.channels) |*update| {
        if (update.meta) |*update_meta| {
            if (update_meta.id != update.id) {
                @panic("server sent invalid channel meta update");
            }
            try host.addOrUpdateChannel(gpa, update_meta);
        }
        if (update.messages.len == @import("Message.zig").Window.window_size) {
            host.qs.upsert_message.run(@src(), host.db, .{
                .uid = update.messages[0].id,
                .origin = update.messages[0].origin,
                .created = update.messages[0].created,
                .update_uid = update.messages[0].update_uid,
                .channel = update.id,
                .kind = .missing_messages_older,
                .author = update.messages[0].author,
                .body = update.messages[0].text,
            });
            for (update.messages[1..]) |*update_message| {
                host.addOrUpdateMessage(update.id, update_message);
            }
        } else {
            for (update.messages) |*update_message| {
                host.addOrUpdateMessage(update.id, update_message);
            }
        }
    }

    for (delta.callers) |*caller| {
        host.addToCall(.{
            .client = caller.id,
            .channel = caller.voice,
            .muted = caller.muted,
            .muted_server = caller.muted_server,
            .deafened = caller.deafened,
            .sharing_screen = caller.sharing_screen,
            .sharing_camera = caller.sharing_camera,
        });
    }

    for (delta.stream_viewers) |*sv| {
        try host.startWatchingStream(gpa, .{
            .viewer = sv.viewer_client_id,
            .stream = sv.stream_id,
        });
    }
}

pub fn addPendingMessage(
    host: *Host,
    gpa: Allocator,
    channel: proto.channel.Id,
    origin: proto.client.OriginId,
    message: []const u8,
) Allocator.Error!void {
    assert(message.len > 0);
    const author_client_id = host.activeClientId().?; // cannot send messages while not connected
    try host.pending_messages.ensureUnusedCapacity(gpa, 1);
    try host.pending_message_bytes.ensureUnusedCapacity(gpa, 1);
    host.pending_messages.putAssumeCapacityNoClobber(origin, .{
        .channel = channel,
        .user_id = author_client_id.user_id,
        .bytes_start = host.pending_message_bytes.items.len,
        .bytes_len = message.len,
    });
    host.pending_message_bytes.appendSliceAssumeCapacity(message);
    host.pending_messages_len += 1;
}

pub fn iteratePendingMessages(host: *Host, channel_id: proto.channel.Id) PendingMessagesIterator {
    if (host.getChannel(channel_id)) |channel| {
        switch (channel.per_kind) {
            .chat => {},
            .voice => log.warn("attempted to iterate messages of voice channel", .{}),
        }
    } else {
        log.warn("attempted to iterate messages of non-existent channel", .{});
    }
    return .{ .channel = channel_id, .message_index = 0 };
}
pub const PendingMessagesIterator = struct {
    channel: proto.channel.Id,
    message_index: usize,
    pub fn next(it: *PendingMessagesIterator, host: *Host) ?struct {
        user_id: proto.user.Id,
        text: []const u8,
    } {
        while (it.message_index < host.pending_messages.count()) {
            const pm = &host.pending_messages.values()[it.message_index];
            it.message_index += 1;
            if (pm.bytes_len != 0 and pm.channel == it.channel) {
                const text = host.pending_message_bytes.items[pm.bytes_start..][0..pm.bytes_len];
                return .{ .user_id = pm.user_id, .text = text };
            }
        } else {
            return null;
        }
    }
};

pub fn newMessage(host: *Host, new: *const proto.server.ChatMessageNew) void {
    host.stopTyping(new.msg.author);

    host.addOrUpdateMessage(new.channel, &new.msg);

    if (host.pending_messages.getPtr(new.origin)) |pending| {
        if (host.activeClientId()) |client_id| {
            if (new.msg.author != client_id.user_id) {
                log.warn("unexpected author on message we sent", .{});
            }
        }
        pending.bytes_len = 0;
        host.pending_messages_len -= 1;
        if (host.pending_messages_len == 0) {
            // No more pending messages, reclaim the memory!
            host.pending_messages.clearRetainingCapacity();
            host.pending_message_bytes.clearRetainingCapacity();
        }
    }
}

fn addOrUpdateMessage(host: *Host, channel_id: proto.channel.Id, message: *const proto.message.Update) void {
    host.qs.upsert_message.run(@src(), host.db, .{
        .uid = message.id,
        .origin = message.origin,
        .created = message.created,
        .update_uid = message.update_uid,
        .channel = channel_id,
        .kind = .fromProto(message.kind),
        .author = message.author,
        .body = message.text,
    });
}

fn clearCallers(host: *Host) void {
    for (host.users.items) |*user| {
        if (user.active_call) |*active_call| {
            host.removeFromCallInner(user.id, active_call);
            user.active_call = null;
        }
    }
    assert(host.stream_viewers.count() == 0);
}

fn getUser(host: *Host, user_id: proto.user.Id) ?*User {
    const adapter: User.IdAdapter = .{ .host = host };
    const index = host.users_by_id.getIndexAdapted(user_id, adapter) orelse return null;
    return &host.users.items[index];
}
pub fn getChannel(host: *Host, channel_id: proto.channel.Id) ?*Channel {
    const adapter: Channel.IdAdapter = .{ .host = host };
    const index = host.channels_by_id.getIndexAdapted(channel_id, adapter) orelse return null;
    return &host.channels.items[index];
}

pub fn getUserDisplay(host: *Host, user_id: proto.user.Id) ?struct {
    name: []const u8,
    avatar: []const u8,
} {
    const u = host.getUser(user_id) orelse return null;
    return .{ .name = u.display_name, .avatar = u.avatar };
}

pub fn getClientVoiceCall(host: *Host, client_id: proto.client.Id) ?struct {
    channel: proto.channel.Id,
    sharing_camera: bool,
    sharing_screen: bool,
} {
    const u = host.getUser(client_id.user_id) orelse return null;
    const ac = &(u.active_call orelse return null);
    if (ac.client_slot != client_id.slot) return null;
    return .{
        .channel = ac.channel,
        .sharing_camera = ac.sharing_camera != null,
        .sharing_screen = ac.sharing_screen != null,
    };
}

pub fn addOrUpdateUser(host: *Host, gpa: Allocator, update: *const proto.user.Update) Allocator.Error!void {
    var string_arena_state = host.string_arena.promote(gpa);
    defer host.string_arena = string_arena_state.state;
    const string_arena = string_arena_state.allocator();

    const handle = try string_arena.dupe(u8, update.handle);
    const display_name = try string_arena.dupe(u8, update.display_name);
    const avatar = try string_arena.dupe(u8, update.avatar);

    try host.users.ensureUnusedCapacity(gpa, 1);
    const adapter: User.IdAdapter = .{ .host = host };
    const gop = try host.users_by_id.getOrPutAdapted(gpa, update.id, adapter);
    errdefer comptime unreachable;
    if (!gop.found_existing) {
        assert(gop.index == host.users.items.len);
        const new = host.users.addOneAssumeCapacity();
        new.active_call = null; // this field's value is preserved below
        new.typing = null; // this field's value is preserved below
    }
    host.users.items[gop.index] = .{
        .id = update.id,
        .created = update.created,
        .update_uid = update.update_uid,
        .invited_by = update.invited_by,
        .power = update.power,
        .handle = handle,
        .display_name = display_name,
        .avatar = avatar,
        .active_call = host.users.items[gop.index].active_call,
        .typing = host.users.items[gop.index].typing,
    };

    host.qs.upsert_user.run(@src(), host.db, .{
        .id = update.id,
        .created = update.created,
        .update_uid = update.update_uid,
        .invited_by = update.invited_by,
        .power = update.power,
        .handle = handle,
        .display_name = display_name,
        .avatar = avatar,
    });
}
pub fn removeUser(host: *Host, user_id: proto.user.Id) void {
    const adapter: User.IdAdapter = .{ .host = host };
    const index = host.users_by_id.getIndexAdapted(user_id, adapter) orelse return;

    if (host.users.items[index].active_call) |*active_call| {
        host.removeFromCallInner(user_id, active_call);
    }

    if (host.users.items[index].typing) |*typing| {
        host.stopTypingInner(user_id, typing);
    }

    host.users_by_id.swapRemoveAt(index);
    const swapped_user = host.users.pop().?; // there is at least 1 user (the user we're removing)
    if (index != host.users.items.len) {
        host.users.items[index] = swapped_user;
    }

    @panic("TODO: update database in Host.removeUser");
}

pub fn addOrUpdateChannel(host: *Host, gpa: Allocator, update: *const proto.channel.Update) Allocator.Error!void {
    var string_arena_state = host.string_arena.promote(gpa);
    defer host.string_arena = string_arena_state.state;
    const string_arena = string_arena_state.allocator();

    const name = try string_arena.dupe(u8, update.name);

    try host.channels.ensureUnusedCapacity(gpa, 1);
    const adapter: Channel.IdAdapter = .{ .host = host };
    const gop = try host.channels_by_id.getOrPutAdapted(gpa, update.id, adapter);
    errdefer comptime unreachable;
    if (!gop.found_existing) {
        assert(gop.index == host.channels.items.len);
        const new = host.channels.addOneAssumeCapacity();
        // The `per_kind` field's value is preserved below, so set it now.
        new.per_kind = switch (update.kind) {
            .chat => .{ .chat = .init },
            .voice => .{ .voice = .init },
        };
    } else {
        const old_kind: proto.channel.Kind = host.channels.items[gop.index].per_kind;
        if (update.kind != old_kind) std.debug.panic(
            "server changed channel kind (was '{t}', now '{t}')",
            .{ update.kind, old_kind },
        );
    }
    host.channels.items[gop.index] = .{
        .id = update.id,
        .update_uid = update.update_uid,
        .name = name,
        .privacy = update.privacy,
        .per_kind = host.channels.items[gop.index].per_kind,
    };

    host.qs.upsert_channel.run(@src(), host.db, .{
        .id = update.id,
        .update_uid = update.update_uid,
        .section = null,
        .sort = 0,
        .name = update.name,
        .kind = update.kind,
        .privacy = update.privacy,
    });
}
pub fn removeChannel(host: *Host, channel_id: proto.channel.Id) void {
    const adapter: Channel.IdAdapter = .{ .host = host };
    const index = host.channels_by_id.getIndexAdapted(channel_id, adapter) orelse return;

    // Remove everyone from the channel
    switch (host.channels.items[index].per_kind) {
        .chat => |*chat| {
            while (chat.first_typing) |typing_user_id| {
                host.stopTyping(typing_user_id);
                assert(chat.first_typing != typing_user_id);
            }
        },
        .voice => |*voice| {
            while (voice.first_caller) |caller_id| {
                host.removeFromCall(caller_id);
                assert(voice.first_caller != caller_id);
            }
        },
    }

    host.channels_by_id.swapRemoveAt(index);
    const swapped_channel = host.channels.pop().?; // there is at least 1 channel (the channel we're removing)
    if (index != host.channels.items.len) {
        host.channels.items[index] = swapped_channel;
    }

    @panic("TODO: update database in Host.removeChannel");
}

pub fn addToCall(host: *Host, opts: struct {
    client: proto.client.Id,
    channel: proto.channel.Id,
    muted: bool,
    muted_server: bool,
    deafened: bool,
    sharing_screen: ?proto.media.Format,
    sharing_camera: ?proto.media.Format,
}) void {
    const user_ptr = host.getUser(opts.client.user_id) orelse {
        log.warn("tried to add non-existent user to call", .{});
        return;
    };
    const channel_ptr = host.getChannel(opts.channel) orelse {
        log.warn("tried to add user to non-existent voice channel", .{});
        return;
    };
    switch (channel_ptr.per_kind) {
        .chat => {
            log.warn("tried to add user to call in a text channel", .{});
            return;
        },
        .voice => {},
    }
    if (user_ptr.active_call) |*active_call| {
        log.warn("user joined a call while already in one; replacing active call", .{});
        host.removeFromCallInner(opts.client.user_id, active_call);
    }
    user_ptr.active_call = .{
        .client_slot = opts.client.slot,
        .channel = opts.channel,
        .muted = opts.muted,
        .muted_server = opts.muted_server,
        .deafened = opts.deafened,
        .sharing_screen = opts.sharing_screen,
        .sharing_camera = opts.sharing_camera,
        .next_caller = null,
        .prev_caller = channel_ptr.per_kind.voice.last_caller,
    };
    if (channel_ptr.per_kind.voice.last_caller) |prev_client_id| {
        assert(channel_ptr.per_kind.voice.first_caller != null);
        const prev_user_ptr = host.getUser(prev_client_id.user_id).?;
        assert(prev_user_ptr.active_call.?.channel == opts.channel);
        assert(prev_user_ptr.active_call.?.client_slot == prev_client_id.slot);
        assert(prev_user_ptr.active_call.?.next_caller == null);
        prev_user_ptr.active_call.?.next_caller = opts.client;
    } else {
        assert(channel_ptr.per_kind.voice.first_caller == null);
        channel_ptr.per_kind.voice.first_caller = opts.client;
    }
    channel_ptr.per_kind.voice.last_caller = opts.client;
}

pub fn updateCallerAudio(host: *Host, opts: struct {
    client: proto.client.Id,
    deafened: bool,
    muted: bool,
    muted_server: bool,
}) void {
    const user_ptr = host.getUser(opts.client.user_id) orelse {
        log.warn("tried to update non-existent user caller state", .{});
        return;
    };
    const caller = &(user_ptr.active_call orelse {
        log.warn("tried to update caller state but the user is not in the call", .{});
        return;
    });
    if (caller.client_slot != opts.client.slot) {
        log.warn("tried to update caller state via the wrong client", .{});
        return;
    }
    caller.deafened = opts.deafened;
    caller.muted = opts.muted;
    caller.muted_server = opts.muted_server;
}

pub fn updateCallerVideo(host: *Host, opts: struct {
    client: proto.client.Id,
    kind: proto.media.StreamKind.Video,
    format: ?proto.media.Format,
}) void {
    const user_ptr = host.getUser(opts.client.user_id) orelse {
        log.warn("tried to update non-existent user caller state", .{});
        return;
    };
    const caller = &(user_ptr.active_call orelse {
        log.warn("tried to update caller state but the user is not in the call", .{});
        return;
    });
    if (caller.client_slot != opts.client.slot) {
        log.warn("tried to update caller state via the wrong client", .{});
        return;
    }
    switch (opts.kind) {
        .screen => caller.sharing_screen = opts.format,
        .camera => caller.sharing_camera = opts.format,
    }
    if (opts.format == null) {
        const stream_id: proto.media.StreamId = switch (opts.kind) {
            .screen => .{ .client_id = opts.client, .kind = .screen },
            .camera => .{ .client_id = opts.client, .kind = .camera },
        };
        host.removeAllViewers(caller.channel, stream_id);
    }
}

fn removeAllViewers(host: *Host, channel_id: proto.channel.Id, stream_id: proto.media.StreamId) void {
    var it = host.iterateCallers(channel_id);
    while (it.next(host)) |caller| {
        _ = host.stream_viewers.swapRemove(.{
            .stream = stream_id,
            .viewer = caller.client_id,
        });
    }
}

fn stopWatchingAllStreams(host: *Host, channel_id: proto.channel.Id, viewer_client_id: proto.client.Id) void {
    var it = host.iterateCallers(channel_id);
    while (it.next(host)) |caller| {
        if (caller.sharing_screen != null) {
            _ = host.stream_viewers.swapRemove(.{ .stream = .{ .client_id = caller.client_id, .kind = .screen }, .viewer = viewer_client_id });
        }
        if (caller.sharing_camera != null) {
            _ = host.stream_viewers.swapRemove(.{ .stream = .{ .client_id = caller.client_id, .kind = .camera }, .viewer = viewer_client_id });
        }
    }
}

pub fn removeFromCall(host: *Host, client_id: proto.client.Id) void {
    const user_ptr = host.getUser(client_id.user_id) orelse {
        log.warn("tried to remove non-existent user from call", .{});
        return;
    };
    const active_call = &(user_ptr.active_call orelse {
        log.warn("tried to remove user from a call they are not in", .{});
        return;
    });
    if (active_call.client_slot != client_id.slot) {
        log.warn("tried to remove user from a call via the wrong client", .{});
        return;
    }
    host.removeFromCallInner(client_id.user_id, active_call);
    user_ptr.active_call = null;
}
fn removeFromCallInner(host: *Host, user_id: proto.user.Id, caller: *const User.ActiveCall) void {
    const client_id: proto.client.Id = .{ .user_id = user_id, .slot = caller.client_slot };
    const channel_ptr = host.getChannel(caller.channel).?;
    assert(channel_ptr.per_kind.voice.first_caller != null);
    assert(channel_ptr.per_kind.voice.last_caller != null);
    if (caller.prev_caller) |prev_client_id| {
        const prev_user_ptr = host.getUser(prev_client_id.user_id).?;
        assert(prev_user_ptr.active_call.?.channel == caller.channel);
        assert(prev_user_ptr.active_call.?.client_slot == prev_client_id.slot);
        assert(prev_user_ptr.active_call.?.next_caller == client_id);
        prev_user_ptr.active_call.?.next_caller = caller.next_caller;
    } else {
        assert(channel_ptr.per_kind.voice.first_caller == client_id);
        channel_ptr.per_kind.voice.first_caller = caller.next_caller;
    }
    if (caller.next_caller) |next_client_id| {
        const next_user_ptr = host.getUser(next_client_id.user_id).?;
        assert(next_user_ptr.active_call.?.channel == caller.channel);
        assert(next_user_ptr.active_call.?.client_slot == next_client_id.slot);
        assert(next_user_ptr.active_call.?.prev_caller == client_id);
        next_user_ptr.active_call.?.prev_caller = caller.prev_caller;
    } else {
        assert(channel_ptr.per_kind.voice.last_caller == client_id);
        channel_ptr.per_kind.voice.last_caller = caller.prev_caller;
    }
    if (caller.sharing_screen != null) {
        host.removeAllViewers(caller.channel, .{ .client_id = client_id, .kind = .screen });
    }
    if (caller.sharing_camera != null) {
        host.removeAllViewers(caller.channel, .{ .client_id = client_id, .kind = .camera });
    }
    host.stopWatchingAllStreams(caller.channel, client_id);
}

pub fn startWatchingStream(host: *Host, gpa: Allocator, opts: struct {
    viewer: proto.client.Id,
    stream: proto.media.StreamId,
}) Allocator.Error!void {
    const viewer_ptr = host.getUser(opts.viewer.user_id) orelse {
        log.warn("tried to update non-existent user caller state", .{});
        return;
    };
    const viewer = &(viewer_ptr.active_call orelse {
        log.warn("tried to update caller state but the user is not in the call", .{});
        return;
    });
    if (viewer.client_slot != opts.viewer.slot) {
        log.warn("tried to update caller state via the wrong client", .{});
        return;
    }

    const streamer_ptr = host.getUser(opts.stream.client_id.user_id) orelse {
        log.warn("tried to update non-existent user caller state", .{});
        return;
    };
    const streamer = &(streamer_ptr.active_call orelse {
        log.warn("tried to update caller state but the user is not in the call", .{});
        return;
    });
    if (streamer.client_slot != opts.stream.client_id.slot) {
        log.warn("tried to update caller state via the wrong client", .{});
        return;
    }

    if (viewer.channel != streamer.channel) {
        log.warn("user tried to start watching a stream in a different channel", .{});
        return;
    }

    try host.stream_viewers.put(gpa, .{ .stream = opts.stream, .viewer = opts.viewer }, {});
}
pub fn stopWatchingStream(host: *Host, opts: struct {
    viewer: proto.client.Id,
    stream: proto.media.StreamId,
}) void {
    if (!host.stream_viewers.swapRemove(.{ .stream = opts.stream, .viewer = opts.viewer })) {
        log.warn("user tried to stop watching a stream they were already not watching", .{});
    }
}

pub fn iterateCallers(host: *Host, channel_id: proto.channel.Id) CallerIterator {
    const channel_ptr = host.getChannel(channel_id) orelse {
        log.warn("tried to iterate callers of non-existent channel", .{});
        return .{ .next_client = null };
    };
    switch (channel_ptr.per_kind) {
        .chat => {
            log.warn("tried to iterate callers of text channel", .{});
            return .{ .next_client = null };
        },
        .voice => |voice| {
            return .{ .next_client = voice.first_caller };
        },
    }
}
pub const CallerIterator = struct {
    next_client: ?proto.client.Id,
    pub fn next(it: *CallerIterator, host: *Host) ?struct {
        client_id: proto.client.Id,
        muted: bool,
        muted_server: bool,
        deafened: bool,
        sharing_screen: ?proto.media.Format,
        sharing_camera: ?proto.media.Format,
    } {
        const client_id = it.next_client orelse return null;
        const user_ptr = host.getUser(client_id.user_id).?;
        const caller = &user_ptr.active_call.?;
        assert(caller.client_slot == client_id.slot);
        it.next_client = caller.next_caller;
        return .{
            .client_id = client_id,
            .muted = caller.muted,
            .muted_server = caller.muted_server,
            .deafened = caller.deafened,
            .sharing_screen = caller.sharing_screen,
            .sharing_camera = caller.sharing_camera,
        };
    }
};

pub fn startTyping(host: *Host, user_id: proto.user.Id, channel_id: proto.channel.Id, when: u64) void {
    const user_ptr = host.getUser(user_id) orelse {
        log.warn("tried to mark non-existent user as typing", .{});
        return;
    };
    const channel_ptr = host.getChannel(channel_id) orelse {
        log.warn("tried to mark user as typing in non-existent channel", .{});
        return;
    };
    switch (channel_ptr.per_kind) {
        .voice => {
            log.warn("tried to mark user as typing in a voice channel", .{});
            return;
        },
        .chat => {},
    }
    if (user_ptr.typing) |*typing| {
        host.stopTypingInner(user_id, typing);
    }
    user_ptr.typing = .{
        .channel = channel_id,
        .when = when,
        .next_typing = null,
        .prev_typing = channel_ptr.per_kind.chat.last_typing,
    };
    if (channel_ptr.per_kind.chat.last_typing) |prev_user_id| {
        assert(channel_ptr.per_kind.chat.first_typing != null);
        const prev_user_ptr = host.getUser(prev_user_id).?;
        assert(prev_user_ptr.typing.?.channel == channel_id);
        assert(prev_user_ptr.typing.?.next_typing == null);
        prev_user_ptr.typing.?.next_typing = user_id;
    } else {
        assert(channel_ptr.per_kind.chat.first_typing == null);
        channel_ptr.per_kind.chat.first_typing = user_id;
    }
    channel_ptr.per_kind.chat.last_typing = user_id;
}
fn stopTyping(host: *Host, user_id: proto.user.Id) void {
    const user_ptr = host.getUser(user_id) orelse {
        log.warn("tried to unmark non-existent user as typing", .{});
        return;
    };
    const typing = &(user_ptr.typing orelse return);
    host.stopTypingInner(user_id, typing);
    user_ptr.typing = null;
}
fn stopTypingInner(host: *Host, user_id: proto.user.Id, typing: *const User.Typing) void {
    const channel_ptr = host.getChannel(typing.channel).?;
    assert(channel_ptr.per_kind.chat.first_typing != null);
    assert(channel_ptr.per_kind.chat.last_typing != null);
    if (typing.prev_typing) |prev_user_id| {
        const prev_user_ptr = host.getUser(prev_user_id).?;
        assert(prev_user_ptr.typing.?.channel == typing.channel);
        assert(prev_user_ptr.typing.?.next_typing == user_id);
        prev_user_ptr.typing.?.next_typing = typing.next_typing;
    } else {
        assert(channel_ptr.per_kind.chat.first_typing == user_id);
        channel_ptr.per_kind.chat.first_typing = typing.next_typing;
    }
    if (typing.next_typing) |next_user_id| {
        const next_user_ptr = host.getUser(next_user_id).?;
        assert(next_user_ptr.typing.?.channel == typing.channel);
        assert(next_user_ptr.typing.?.prev_typing == user_id);
        next_user_ptr.typing.?.prev_typing = typing.prev_typing;
    } else {
        assert(channel_ptr.per_kind.chat.last_typing == user_id);
        channel_ptr.per_kind.chat.last_typing = typing.prev_typing;
    }
}

pub fn updateTyping(host: *Host, channel_id: proto.channel.Id, now: u64) struct {
    num_typing: u32,
    /// The nuber of nanoseconds after which another update may be necessary.
    ///
    /// Should be ignored if `num_typing` is 0.
    ns_to_expiry: u64,
} {
    const channel_ptr = host.getChannel(channel_id) orelse {
        log.warn("tried to update typing of non-existent channel", .{});
        return .{ .num_typing = 0, .ns_to_expiry = std.math.maxInt(u64) };
    };
    var next_user_id: ?proto.user.Id = switch (channel_ptr.per_kind) {
        .voice => {
            log.warn("tried to update typing of voice channel", .{});
            return .{ .num_typing = 0, .ns_to_expiry = std.math.maxInt(u64) };
        },
        .chat => |chat| chat.first_typing,
    };

    const expire_after_ns = 3 * std.time.ns_per_s;

    var num_typing: u32 = 0;
    var ns_to_expiry: u64 = std.math.maxInt(u64);
    while (next_user_id) |user_id| {
        const user_ptr = host.getUser(user_id).?;
        const typing = &user_ptr.typing.?;
        assert(typing.channel == channel_id);
        next_user_id = typing.next_typing;
        const ns_elapsed = now - typing.when;
        if (ns_elapsed >= expire_after_ns) {
            host.stopTypingInner(user_id, typing);
            user_ptr.typing = null;
        } else {
            num_typing += 1;
            ns_to_expiry = @min(ns_to_expiry, expire_after_ns - ns_elapsed);
        }
    }
    return .{
        .num_typing = num_typing,
        .ns_to_expiry = ns_to_expiry,
    };
}

pub fn iterateTyping(host: *Host, channel_id: proto.channel.Id) TypingIterator {
    const channel_ptr = host.getChannel(channel_id) orelse {
        log.warn("tried to iterate typing of non-existent channel", .{});
        return .{ .next_user = null };
    };
    switch (channel_ptr.per_kind) {
        .voice => {
            log.warn("tried to iterate typing of voice channel", .{});
            return .{ .next_user = null };
        },
        .chat => |chat| {
            return .{ .next_user = chat.first_typing };
        },
    }
}
pub const TypingIterator = struct {
    next_user: ?proto.user.Id,
    pub fn next(it: *TypingIterator, host: *Host) ?proto.user.Id {
        const user_id = it.next_user orelse return null;
        const user_ptr = host.getUser(user_id).?;
        const typing = &user_ptr.typing.?;
        it.next_user = typing.next_typing;
        return user_id;
    }
};

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.host);
const Allocator = std.mem.Allocator;
const Io = std.Io;

const proto = @import("../proto.zig");
const Database = @import("../awebo.zig").Database;
const Core = @import("Core.zig");
