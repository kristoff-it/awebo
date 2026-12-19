const Host = @This();
const context = @import("options").context;
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const proto = @import("../proto.zig");
const Channel = @import("Channel.zig");
const User = @import("User.zig");

const log = std.log.scoped(.awebo_host);

name: []const u8 = "",
logo: []const u8 = "", // TODO: draw default logo
epoch: i64 = 0,
channels: Channels = .{},
users: Users = .{},

pub fn deinit(hs: *Host, gpa: std.mem.Allocator) void {
    gpa.free(hs.name);
    gpa.free(hs.logo);
    hs.users.deinit(gpa);
    hs.channels.deinit(gpa);
}

pub fn computeDelta(
    host: *Host,
    arena: Allocator,
    clients: anytype, // sorry horrible temp hack
    client_id: proto.client.Id,
    client_max_uid: proto.Uid,
    server_max_uid: proto.Uid,
) !proto.server.HostSync {
    if (context != .server) @compileError("server only");

    log.debug("computing delta for user {} max_uid {}", .{
        client_id.user_id, client_max_uid,
    });

    var delta_users: std.ArrayList(proto.user.Update) = .empty;
    var delta_channels: std.ArrayList(proto.server.HostSync.ChannelDelta) = .empty;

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
            .chat => |chat| if (chat.messages.latest()) |m|
                m.id.uid().compare(.gt, client_max_uid)
            else
                false,
        };

        if (!has_new_message and ch.update_uid.compare(.lte, client_max_uid)) continue;

        const new_messages: []const proto.message.Update = new_messages: {
            if (!has_new_message) break :new_messages &.{};

            const messages = &ch.kind.chat.messages;
            assert(messages.len > 0);

            const orig_tail = messages.tail;
            const orig_len = messages.len;
            defer {
                messages.tail = orig_tail;
                messages.len = orig_len;
            }
            while (messages.oldest().?.id.uid().compare(.lte, client_max_uid)) {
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
    var stream_viewers: std.ArrayList(proto.server.HostSync.StreamViewer) = .empty;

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
            .sharing_screen = format: {
                const s = state orelse break :format null;
                const share = s.share.get(.screen) orelse break :format null;
                break :format share.format;
            },
            .sharing_camera = format: {
                const s = state orelse break :format null;
                const share = s.share.get(.camera) orelse break :format null;
                break :format share.format;
            },
        });
        if (state) |s| {
            try stream_viewers.ensureUnusedCapacity(arena, s.watching.count());
            for (s.watching.keys()) |stream_id| {
                stream_viewers.appendAssumeCapacity(.{
                    .viewer_client_id = cid,
                    .stream_id = stream_id,
                });
            }
        }
    }

    return .{
        .server_max_uid = server_max_uid,
        .name = host.name,
        .epoch = host.epoch,
        .users = delta_users.items,
        .channels = delta_channels.items,
        .callers = callers.items,
        .stream_viewers = stream_viewers.items,
    };
}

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
