const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const proto = @import("../proto.zig");
const wire = @import("wire.zig");

pub const Packet = union(enum(u8)) {
    // Replies to client packets
    authenticate_reply: AuthenticateReply = 'a',
    invite_info_reply: InviteInfoReply = 'i',
    client_request_reply: ClientRequestReply = 'R',
    search_messages_reply: SearchMessagesReply = 'F',

    // "Event" packets (as opposed to replies)
    host_sync: HostSync = 'S',
    callers_update: CallersUpdate = 'C',
    media_connection_details: MediaConnectionDetails = 'm',
    chat_typing: ChatTyping = 'T',
    chat_message_new: ChatMessageNew = 'M',
    chat_history: ChatHistory = 'h',
    channels_update: ChannelsUpdate = 'H',

    pub fn write(packet: Packet, w: *Io.Writer) (Io.Writer.Error || error{SliceTooBig})!void {
        return wire.write(Packet, packet, w);
    }

    pub fn read(arena: Allocator, r: *Io.Reader) (Allocator.Error || error{ ReadFailed, InvalidPacket })!Packet {
        return wire.read(Packet, arena, r);
    }
};

pub const AuthenticateReply = struct {
    protocol_version: u32,
    result: Result,

    pub const Result = union(Tag) {
        authorized,
        unauthorized: struct {
            code: ErrorCode,
            msg: []const u8 = "",

            pub const proto_slice_lens = .{
                .msg = u16,
            };
        },

        pub const Tag = enum(u8) { authorized, unauthorized };
    };

    pub const ErrorCode = enum(u32) {
        unsupported_method,
        invalid_credentials,
        banned_user,
    };
};

pub const InviteInfoReply = struct {
    server_name: []const u8,

    pub const proto_slice_lens = .{
        .server_name = u16,
    };
};

/// Sent by the server to a client, usually by using a convenience
/// `reply` method from the original request. Complex requests might
/// have a dedicated reply type.
pub const ClientRequestReply = struct {
    request_tag: proto.client.Packet.Tag,
    origin: u64,
    result: Result,

    pub const Result = union(Tag) {
        ok,
        rate_limit,
        no_permission,
        err: struct {
            code: u32, // request-specific error code
            msg: []const u8 = "",

            pub const proto_slice_lens = .{
                .msg = u16,
            };
        },
        pub const Tag = enum(u8) { ok, rate_limit, no_permission, err };
        pub const proto_slice_lens = .{
            .ok = u32,
        };
    };
};

pub const HostSync = struct {
    client_id: proto.client.Id,
    server_max_uid: proto.Uid,
    name: []const u8,
    epoch: i64,
    callers: []const Caller,
    users: struct {
        full: []proto.user.Id,
        delta: []proto.user.Update,
        pub const proto_slice_lens = .{
            .full = u64,
            .delta = u64,
        };
    },
    channels: struct {
        full: []proto.channel.Id,
        delta: []ChannelDelta,

        pub const proto_slice_lens = .{
            .full = u64,
            .delta = u64,
        };
    },

    pub const Caller = struct {
        id: proto.client.Id,
        voice: proto.channel.Id,

        muted: bool,
        muted_server: bool,
        deafened: bool,

        sharing_screen: ?proto.media.Format,
        sharing_camera: ?proto.media.Format,
        watching: []proto.media.StreamId,

        pub const proto_slice_lens = .{
            .watching = u32,
        };
    };

    pub const ChannelDelta = struct {
        id: proto.channel.Id,
        meta: ?proto.channel.Update,
        messages: []const proto.message.Update,
        pub const proto_slice_lens = .{
            .messages = u8,
        };
        // modified_messages: []proto.message.Update,
    };

    pub fn format(hs: *const HostSync, w: *Io.Writer) !void {
        try w.print("HostSync(client_id: {f} name: '{s}' users: ({} {s}) [", .{
            hs.client_id,
            hs.name,
            hs.users.delta.len,
            if (hs.users.full.len > 0)
                "full"
            else
                "",
        });

        for (hs.users.delta, 0..) |u, i| {
            try w.print("(id: {} i: {?} uid: {})", .{ u.id, u.invited_by, u.update_uid });
            if (i < hs.users.delta.len - 1) {
                try w.writeAll(", ");
            }
        }

        try w.print("] channels: ({}) [", .{hs.channels.delta.len});

        for (hs.channels.delta, 0..) |ch, i| {
            try w.print("(id: {} uid: {?} msgs: {?})", .{
                ch.id,
                if (ch.meta) |m| m.update_uid else null,
                if (ch.meta) |m| switch (m.kind) {
                    .voice => null,
                    .chat => ch.messages.len,
                } else null,
            });
            if (i < hs.channels.delta.len - 1) {
                try w.writeAll(", ");
            }
        }

        try w.writeAll("])");
    }

    pub const proto_slice_lens = .{
        .name = u64,
        .callers = u64,
    };
};

pub const CallersUpdate = struct {
    id: proto.client.Id,
    action: union(enum(u8)) {
        join: struct {
            voice: proto.channel.Id,
            muted: bool = false,
            muted_server: bool = false,
            deafened: bool = false,
        },
        leave,
        channel_move: struct {
            voice_old: proto.channel.Id,
            voice_new: proto.channel.Id,
        },
        audio: struct {
            muted: bool = false,
            muted_server: bool = false,
            deafened: bool = false,
        },
        share_begin: struct {
            kind: SessionKind,
            format: proto.media.Format,
        },
        share_watch_join: struct {
            stream: proto.media.StreamId,
        },
        share_watch_leave: struct {
            stream: proto.media.StreamId,
        },
        share_end: SessionKind,
    },

    const SessionKind = enum(u8) { screen, camera };
};

pub const MediaConnectionDetails = struct {
    voice: proto.channel.Id,
    nonce: u64,
};

pub const ChatTyping = struct {
    uid: proto.user.Id,
    channel: proto.channel.Id,
};

pub const ChatMessageNew = struct {
    origin: u64,
    channel: proto.channel.Id,
    msg: proto.message.Update,
};

pub const ChatHistory = struct {
    origin: u64,
    // TODO: this should be removed once we can
    //       cross-reference origins
    channel: proto.channel.Id,
    history: []proto.message.Update,

    pub const proto_slice_lens = .{
        .history = u64,
    };
};

pub const ChannelsUpdate = struct {
    op: enum(u8) { create, delete },
    channels: []const proto.channel.Update,

    pub const proto_slice_lens = .{
        .channels = u32,
    };
};

pub const SearchMessagesReply = struct {
    origin: u64,
    results: []const Result,

    pub const Result = struct {
        channel: proto.channel.Id,
        preview: proto.message.Update,
    };

    pub const proto_slice_lens = .{
        .results = u32,
    };
};
