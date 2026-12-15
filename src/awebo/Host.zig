const Host = @This();
const context = @import("options").context;
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const proto = @import("../proto.zig");
const HostSync = proto.server.HostSync;
const Database = @import("Database.zig");
const Channel = @import("Channel.zig");
const User = @import("User.zig");
const Caller = @import("Caller.zig");

const log = std.log.scoped(.awebo_host);

name: []const u8 = "",
logo: []const u8 = "", // TODO: draw default logo
epoch: i64 = 0,
// max_uid: proto.Uid = 0,
channels: Channels = .{},
users: Users = .{},

client: switch (context) {
    .client => ClientOnly,
    .server => struct {
        fn deinit(_: @This(), _: Allocator) void {}
    },
} = .{},

pub fn deinit(hs: *Host, gpa: std.mem.Allocator) void {
    gpa.free(hs.name);
    gpa.free(hs.logo);
    hs.users.deinit(gpa);
    hs.channels.deinit(gpa);
    hs.client.deinit(gpa);
}

pub fn computeDelta(
    host: *Host,
    arena: Allocator,
    clients: anytype, // sorry horrible temp hack
    client_id: proto.client.Id,
    client_max_uid: proto.Uid,
    server_max_uid: proto.Uid,
) !HostSync {
    if (context != .server) @compileError("server only");

    log.debug("computing delta for user {} max_uid {}", .{
        client_id.user_id, client_max_uid,
    });

    var delta_users: std.ArrayList(proto.user.Update) = .empty;
    var delta_channels: std.ArrayList(HostSync.ChannelDelta) = .empty;

    for (host.users.items.values()) |u| {
        if (u.update_uid.compare(.lte, client_max_uid)) continue;
        try delta_users.append(arena, .{
            .id = u.id,
            .update_uid = u.update_uid,
            .created = u.created,
            .invited_by = u.invited_by,
            .power = u.power,
            .handle = u.handle,
            .display_name = u.display_name,
            .avatar = u.avatar,
        });
    }

    for (host.channels.items.values()) |*ch| {
        const has_new_message = switch (ch.kind) {
            .voice => false,
            .chat => |chat| if (chat.server.messages.latest()) |m|
                m.id.uid().compare(.gt, client_max_uid)
            else
                false,
        };

        if (!has_new_message and ch.update_uid.compare(.lte, client_max_uid)) continue;

        const new_messages: []const proto.message.Update = new_messages: {
            if (!has_new_message) break :new_messages &.{};

            const messages = &ch.kind.chat.server.messages;
            assert(messages.len > 0);

            const orig_tail = messages.tail;
            const orig_len = messages.len;
            defer {
                messages.tail = orig_tail;
                messages.len = orig_len;
            }
            while (messages.at(0).id.uid().compare(.lte, client_max_uid)) {
                messages.tail +%= 1;
                messages.len -= 1;
            }

            const slices = messages.slices();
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
        };

        try delta_channels.append(arena, .{
            .id = ch.id,
            .meta = if (ch.update_uid.compare(.gt, client_max_uid)) .{
                .id = ch.id,
                .name = ch.name,
                .update_uid = ch.update_uid,
                .privacy = ch.privacy,
                .kind = ch.kind,
            } else null,
            .messages = new_messages,
        });
    }

    for (delta_channels.items) |dc| {
        for (dc.messages) |m| {
            log.debug("scanning delta message text = {s}", .{m.text});
        }
    }

    var callers: std.ArrayList(proto.server.HostSync.Caller) = .empty;

    var maybe_client = clients.head;
    while (maybe_client) |c| : (maybe_client = c.next) {
        const voice = c.voice orelse continue;
        const cid = c.authenticated orelse continue;
        const state = clients.voice_index.get(voice.id).?.get(c);
        try callers.append(arena, .{
            .id = cid,
            .voice = voice.id,
            .muted = if (state) |s| s.muted else false,
            .muted_server = if (state) |s| s.muted_server else false,
            .deafened = if (state) |s| s.deafened else false,
            .sharing_screen = if (state) |s| s.share.screen else null,
            .sharing_camera = if (state) |s| s.share.camera else null,
            .watching = if (state) |s| s.watching.keys() else &.{},
        });
    }

    return .{
        .client_id = client_id,
        .server_max_uid = server_max_uid,
        .name = host.name,
        .epoch = host.epoch,
        .users = .{ .full = &.{}, .delta = delta_users.items },
        .channels = .{ .full = &.{}, .delta = delta_channels.items },
        .callers = callers.items,
    };
}

pub fn sync(host: *Host, gpa: Allocator, delta: *const HostSync) void {
    if (context != .client) @compileError("client only");

    host.client.id = delta.client_id;
    const conn = host.client.status.connected;
    host.client.status = .{ .synced = conn };

    const db = host.client.db;
    const qs = &host.client.qs;

    {
        gpa.free(host.name);
        host.name = &.{};
        host.name = gpa.dupe(u8, delta.name) catch |err| switch (err) {
            error.OutOfMemory => @panic("oom"),
        };
        host.epoch = delta.epoch;
        qs.upsert_host_kv.run(@src(), db, .{
            .key = "name",
            .value = .init(host.name),
        });
    }

    for (delta.users.delta) |user_update| {
        const new_user: User = .{
            .id = user_update.id,
            .created = user_update.created,
            .update_uid = user_update.update_uid,
            .invited_by = user_update.invited_by,
            .power = user_update.power,
            .handle = gpa.dupe(u8, user_update.handle) catch @panic("oom"),
            .display_name = gpa.dupe(u8, user_update.display_name) catch @panic("oom"),
            .avatar = gpa.dupe(u8, user_update.avatar) catch @panic("oom"),
        };
        if (host.users.get(new_user.id)) |u| {
            u.deinit(gpa);
            u.* = new_user;
        } else {
            host.users.set(gpa, new_user) catch @panic("oom");
        }

        std.log.debug("upsert {f}", .{new_user});

        qs.upsert_user.run(@src(), db, .{
            .id = new_user.id,
            .created = 0,
            .update_uid = new_user.update_uid,
            .invited_by = new_user.invited_by,
            .power = new_user.power,
            .handle = new_user.handle,
            .display_name = new_user.display_name,
            .avatar = null,
        });
    }

    for (delta.channels.delta) |ch_delta| {
        const meta = ch_delta.meta;
        const messages = ch_delta.messages;
        assert(meta != null or messages.len > 0);

        if (meta) |*meta_update| {
            const new_meta: Channel = .{
                .id = meta_update.id,
                .name = gpa.dupe(u8, meta_update.name) catch @panic("oom"),
                .update_uid = meta_update.update_uid,
                .privacy = meta_update.privacy,
                .kind = switch (meta_update.kind) {
                    .chat => .{ .chat = .{} },
                    .voice => .{ .voice = .{} },
                },
            };
            if (host.channels.get(ch_delta.id)) |ch| {
                assert(@as(proto.channel.Kind, ch.kind) == new_meta.kind);
                ch.sync(gpa, db, qs, &new_meta);
            } else {
                host.channels.set(gpa, new_meta) catch @panic("oom");
            }

            qs.upsert_channel.run(@src(), db, .{
                .id = ch_delta.id,
                .update_uid = new_meta.update_uid,
                .section = null,
                .sort = 0,
                .name = new_meta.name,
                .kind = new_meta.kind,
                .privacy = new_meta.privacy,
            });
        }

        var first = true;
        const total_len = ch_delta.messages.len;
        for (ch_delta.messages) |msg| {
            if (total_len == Channel.window_size and first) {
                qs.insert_message_or_ignore.run(@src(), db, .{
                    .uid = msg.id,
                    .origin = msg.origin,
                    .created = msg.created,
                    .update_uid = msg.update_uid,
                    .channel = ch_delta.id,
                    .kind = .missing_messages_older,
                    .author = msg.author,
                    .body = msg.text,
                });

                first = false;
                continue;
            }

            log.debug("upsert msg {}", .{msg.id});
            qs.upsert_message.run(@src(), db, .{
                .uid = msg.id,
                .origin = msg.origin,
                .created = msg.created,
                .update_uid = msg.update_uid,
                .kind = .fromProto(msg.kind),
                .channel = ch_delta.id,
                .author = msg.author,
                .body = msg.text,
            });
        }
    }

    for (delta.callers) |c| {
        var watching: std.array_hash_map.Auto(proto.media.StreamId, void) = .empty;
        watching.ensureUnusedCapacity(gpa, c.watching.len) catch @panic("oom");
        for (c.watching) |stream_id| watching.putAssumeCapacity(stream_id, {});
        host.client.callers.set(gpa, .{
            .id = c.id,
            .voice = c.voice,
            .state = .{
                .muted = c.muted,
                .muted_server = c.muted_server,
                .deafened = c.deafened,
                .watching = watching,
                .share = .{
                    .screen = c.sharing_screen,
                    .camera = c.sharing_camera,
                },
            },
        }) catch oom();
    }
}

pub const ClientOnly = struct {
    const network = @import("../client/Core/network.zig");
    const ui = @import("../client/Core/ui.zig");

    pub const Id = u32;

    pub fn deinit(c: *ClientOnly, gpa: Allocator) void {
        c.db.close();
        c.callers.deinit(gpa);
        c.pending_requests.deinit(gpa);
    }

    identity: []const u8 = undefined,
    host_id: Id = undefined,
    max_uid: proto.Uid = undefined,
    id: proto.client.Id = undefined,
    username: []const u8 = undefined,
    password: []const u8 = undefined,
    db: Database = undefined,
    qs: Database.CommonQueries = undefined,

    callers: Callers = .{},

    input_buf: [256]u8 = undefined,
    input_len: usize = 0,
    active_channel: ?proto.channel.Id = null,

    // connection: ?*network.HostConnection = null,
    status: Status = .connecting,

    pending_requests: std.AutoArrayHashMapUnmanaged(u64, *u8) = .{},

    last_sent_typing: u64 = 0,

    pub const Status = union(enum) {
        connecting, // essentially the same as .disconected but should NOT be shown in UI
        connected: *network.HostConnection, // TODO: this maybe should be host state
        synced: *network.HostConnection,
        disconnected: u64, // essentially the esame as .connecting but should be shown in UI
        reconnecting,
        deleting, // host is being deleted
    };
};

pub const Users = struct {
    items: std.AutoArrayHashMapUnmanaged(proto.user.Id, User) = .{},
    indexes: struct {
        handle: std.StringHashMapUnmanaged(proto.user.Id) = .{},
    } = .{},

    pub fn deinit(u: *const Users, gpa: std.mem.Allocator) void {
        for (u.items.values()) |user| user.deinit(gpa);
        @constCast(&u.items).deinit(gpa);
        @constCast(&u.indexes.handle).deinit(gpa);
    }

    pub fn set(u: *Users, gpa: std.mem.Allocator, user: User) !void {
        const gop = try u.items.getOrPut(gpa, user.id);
        if (gop.found_existing) {
            const new_handle = std.mem.eql(u8, user.handle, gop.value_ptr.handle);
            if (new_handle) {
                assert(u.indexes.handle.remove(gop.value_ptr.handle));
                try u.indexes.handle.put(gpa, user.handle, user.id);
            }
            gop.value_ptr.deinit(gpa);
        } else {
            try u.indexes.handle.put(gpa, user.handle, user.id);
        }

        gop.value_ptr.* = user;
    }

    pub fn get(u: Users, id: proto.user.Id) ?*User {
        return u.items.getPtr(id);
    }

    pub fn getId(u: Users, handle_: []const u8) ?proto.user.Id {
        return u.indexes.handle.get(handle_);
    }

    pub fn handle(u: Users, handle_: []const u8) ?*User {
        const id = u.getId(handle_) orelse return null;
        return u.get(id);
    }
};

pub const Channels = struct {
    items: std.AutoArrayHashMapUnmanaged(proto.channel.Id, Channel) = .{},
    indexes: struct {
        name: std.StringHashMapUnmanaged(proto.channel.Id) = .{},
    } = .{},

    pub fn deinit(c: *const @This(), gpa: std.mem.Allocator) void {
        var it = c.items.iterator();
        while (it.next()) |kv| kv.value_ptr.deinit(gpa);
        @constCast(&c.items).deinit(gpa);
        @constCast(&c.indexes.name).deinit(gpa);
    }

    pub fn set(u: *@This(), gpa: std.mem.Allocator, channel: Channel) !void {
        const gop = try u.items.getOrPut(gpa, channel.id);
        if (gop.found_existing) {
            const new_name = std.mem.eql(u8, channel.name, gop.value_ptr.name);
            if (new_name) {
                assert(u.indexes.name.remove(gop.value_ptr.name));
                try u.indexes.name.put(gpa, channel.name, channel.id);
            }
            gop.value_ptr.deinit(gpa);
        } else {
            try u.indexes.name.put(gpa, channel.name, channel.id);
        }

        gop.value_ptr.* = channel;
    }

    pub fn get(u: @This(), id: proto.channel.Id) ?*Channel {
        return u.items.getPtr(id);
    }

    pub fn getId(u: @This(), name_: []const u8) ?proto.channel.Id {
        return u.indexes.name.get(name_);
    }

    pub fn name(u: @This(), name_: []const u8) ?*Channel {
        const id = u.getId(name_) orelse return null;
        return u.get(id);
    }
};

pub const Callers = struct {
    items: std.AutoArrayHashMapUnmanaged(proto.client.Id, Caller) = .{},
    indexes: struct {
        rooms: std.AutoHashMapUnmanaged(
            proto.channel.Id,
            std.AutoArrayHashMapUnmanaged(proto.client.Id, void),
        ) = .{},
    } = .{},

    pub fn deinit(callers: *Callers, gpa: std.mem.Allocator) void {
        callers.items.deinit(gpa);
        var it = callers.indexes.rooms.valueIterator();
        while (it.next()) |room| {
            room.deinit(gpa);
        }
        callers.indexes.rooms.deinit(gpa);
    }

    pub fn set(
        callers: *Callers,
        gpa: std.mem.Allocator,
        caller: Caller,
    ) !void {
        const gop = try callers.items.getOrPut(gpa, caller.id);
        const old_caller = gop.value_ptr;
        if (gop.found_existing) {
            if (caller.voice != old_caller.voice) {
                const old_room = callers.indexes.rooms.getPtr(old_caller.voice).?;
                if (old_room.count() == 1) {
                    std.debug.assert(old_room.keys()[0] == caller.id);
                    _ = callers.indexes.rooms.remove(old_caller.voice);
                } else {
                    _ = old_room.swapRemove(caller.id);
                }
            }
        } else {
            const room_gop = try callers.indexes.rooms.getOrPut(gpa, caller.voice);
            if (!room_gop.found_existing) {
                room_gop.value_ptr.* = .{};
            }

            try room_gop.value_ptr.put(gpa, caller.id, {});
        }

        gop.value_ptr.* = caller;
    }

    pub fn remove(callers: *Callers, cid: proto.client.Id) !void {
        const caller = callers.items.get(cid) orelse {
            std.log.debug("tried to remove caller {}, but no entry was found, ignoring", .{cid});
            return;
        };

        for (caller.state.watching.keys()) |stream_id| {
            callers.removeViewer(cid, stream_id);
        }

        if (caller.state.share.screen != null) {
            callers.removeStream(.{ .client_id = cid, .kind = .screen });
        }

        assert(callers.items.swapRemove(cid));

        const room = callers.indexes.rooms.getPtr(caller.voice).?;
        if (room.count() == 1) {
            std.debug.assert(room.keys()[0] == cid);
            _ = callers.indexes.rooms.remove(caller.voice);
        } else {
            _ = room.swapRemove(cid);
        }
    }

    pub fn get(callers: *const Callers, cid: proto.client.Id) ?*Caller {
        return callers.items.getPtr(cid);
    }

    pub fn getVoiceRoom(callers: *const Callers, rid: proto.channel.Id) ?[]const proto.client.Id {
        const room = callers.indexes.rooms.get(rid) orelse return null;
        return room.keys();
    }

    pub fn addStream(
        callers: *Callers,
        sid: proto.media.StreamId,
        format: proto.media.Format,
    ) void {
        const caller = callers.get(sid.client_id) orelse {
            log.debug("unable to find caller {f} for update: {}", .{ sid, format });
            return;
        };

        switch (sid.kind) {
            else => @panic("bad message"),
            .screen => {
                assert(caller.state.share.screen == null);
                caller.state.share.screen = format;
            },
            .camera => {
                assert(caller.state.share.camera == null);
                caller.state.share.camera = format;
            },
        }
    }

    pub fn removeStream(callers: *Callers, sid: proto.media.StreamId) void {
        const caller = callers.get(sid.client_id) orelse {
            log.debug("unable to find caller {f} for stream removal", .{sid});
            return;
        };

        switch (sid.kind) {
            else => @panic("bad message"),
            .screen => {
                caller.state.share.screen = null;
            },
            .camera => {
                caller.state.share.camera = null;
            },
        }

        if (callers.getVoiceRoom(caller.voice)) |clients_in_call| {
            for (clients_in_call) |other_client| {
                const other_caller = callers.get(other_client) orelse continue;
                _ = other_caller.state.watching.swapRemove(sid);
            }
        }
    }

    pub fn addViewer(
        callers: *Callers,
        gpa: Allocator,
        viewer: proto.client.Id,
        sid: proto.media.StreamId,
    ) !void {
        assert(sid.kind == .screen);

        const caller = callers.get(viewer) orelse {
            log.debug("unable to find caller {f} to become a viewer of {f}", .{ viewer, sid });
            return;
        };

        try caller.state.watching.putNoClobber(gpa, sid, {});
    }

    pub fn removeViewer(callers: *Callers, viewer: proto.client.Id, sid: proto.media.StreamId) void {
        switch (sid.kind) {
            .voice, .reserved => unreachable,
            .camera, .screen => {
                const caller = callers.get(viewer) orelse {
                    log.debug("unable to find caller {f} to remove a viewer of {f}", .{ viewer, sid });
                    return;
                };

                assert(caller.state.watching.swapRemove(sid));
            },
        }
    }
};

fn oom() noreturn {
    std.process.fatal("oom", .{});
}
