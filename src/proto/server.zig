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

    /// Sent by the server periodically to ensure the client is still responding. The client should
    /// respond with `proto.client.Packet.pong`.
    ping: struct { nonce: u64 } = 'p',

    // "Event" packets (as opposed to replies)
    host_sync: HostSync = 'S',
    callers_update: CallersUpdate = 'V',
    media_connection_details: MediaConnectionDetails = 'm',
    chat_typing: ChatTyping = 'T',
    chat_message_new: ChatMessageNew = 'M',
    chat_history: ChatHistory = 'h',
    /// A channel was created or modified.
    channel_update: proto.channel.Update = 'C',
    /// A channel was deleted.
    channel_delete: proto.channel.Id = 'c',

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
        authorized: proto.client.Id,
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
    server_max_uid: proto.Uid,
    name: []const u8,
    epoch: i64,
    callers: []const Caller,
    stream_viewers: []const StreamViewer,
    users: []const proto.user.Update,
    channels: []const ChannelDelta,

    pub const Caller = struct {
        id: proto.client.Id,
        voice: proto.channel.Id,

        muted: bool,
        muted_server: bool,
        deafened: bool,

        sharing_screen: ?proto.media.Format,
        sharing_camera: ?proto.media.Format,
    };

    pub const StreamViewer = struct {
        viewer_client_id: proto.client.Id,
        stream_id: proto.media.StreamId,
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
        try w.print("HostSync(name: '{s}' users: {} [", .{
            hs.name,
            hs.users.len,
        });

        for (hs.users, 0..) |u, i| {
            try w.print("(id: {} i: {?} uid: {})", .{ u.id, u.invited_by, u.update_uid });
            if (i < hs.users.len - 1) {
                try w.writeAll(", ");
            }
        }

        try w.print("] channels: ({}) [", .{hs.channels.len});

        for (hs.channels, 0..) |ch, i| {
            try w.print("(id: {} uid: {?} msgs: {?})", .{
                ch.id,
                if (ch.meta) |m| m.update_uid else null,
                if (ch.meta) |m| switch (m.kind) {
                    .voice => null,
                    .chat => ch.messages.len,
                } else null,
            });
            if (i < hs.channels.len - 1) {
                try w.writeAll(", ");
            }
        }

        try w.writeAll("])");
    }

    pub const proto_slice_lens = .{
        .name = u64,
        .callers = u64,
        .stream_viewers = u64,
        .users = u64,
        .channels = u64,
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
            muted: bool,
            muted_server: bool,
            deafened: bool,
        },
        share_begin: struct {
            kind: proto.media.StreamKind.Video,
            format: proto.media.Format,
        },
        share_end: proto.media.StreamKind.Video,
        share_start_watching: proto.media.StreamId,
        share_stop_watching: proto.media.StreamId,
        /// Like `share_start_watching`, except `id` is the client being sent this message, so this
        /// packet is an acknowledgement of their request.
        share_self_start_watching: struct {
            stream_id: proto.media.StreamId,
            format: proto.media.Format,
            extradata: []const u8,
            pub const proto_slice_lens = .{
                .extradata = u32,
            };
        },
    },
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
