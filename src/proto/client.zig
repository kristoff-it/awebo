const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const server = @import("server.zig");
const proto = @import("../proto.zig");
const wire = @import("wire.zig");

pub const Packet = union(enum(u8)) {
    authenticate: Authenticate = 'A',
    invite_info: InviteInfo = 'I',
    sign_up: SignUp = 'S',
    call_join: CallJoin = 'J',
    call_update: CallUpdate = 'k',
    call_share_begin: CallShareBegin = 'K',
    call_share_end: CallShareEnd = 's',
    call_share_watch: CallShareWatch = 'q',
    call_leave: void = 'j',
    chat_history_get: ChatHistoryGet = 'H',
    chat_typing_notify: ChatTypingNotify = 'T',
    chat_message_send: ChatMessageSend = 'M',
    channel_create: ChannelCreate = 'C',
    search_messages: SearchMessages = 'F',

    // Response to `proto.server.Packet.ping`.
    pong: struct { nonce: u64 } = 'p',

    pub const Tag = @typeInfo(Packet).@"union".tag_type.?;

    pub fn write(packet: Packet, w: *Io.Writer) (Io.Writer.Error || error{SliceTooBig})!void {
        return wire.write(Packet, packet, w);
    }

    pub fn read(arena: Allocator, r: *Io.Reader) (Allocator.Error || error{ ReadFailed, InvalidPacket })!Packet {
        return wire.read(Packet, arena, r);
    }
};

/// A user may connect on multiple clients simultaneously; different clients for the same user are
/// differentiated by their "slot" which is a 4-bit integer (therefore allowing 16 simultaneous
/// connections per user). See also `Id`.
pub const Slot = enum(u4) { _ };

/// A client is identified by a user ID alongside a `Slot`.
pub const Id = packed struct(u30) {
    user_id: proto.user.Id,
    slot: Slot,

    pub const invalid: proto.client.Id = .{
        .user_id = .invalid,
        .slot = @fromBackingInt(0),
    };

    pub fn toInt(id: Id) @Int(.unsigned, @bitSizeOf(Id)) {
        return @bitCast(id);
    }
    pub fn format(id: Id, w: *Io.Writer) !void {
        try w.print("{f}-{d}", .{ id.user_id, id.slot });
    }

    pub fn eql(lhs: Id, rhs: Id) bool {
        return @backingInt(lhs) == @backingInt(rhs);
    }
};

pub const OriginId = u64;

/// This is the first request that the client sends before even knowing
/// which version of the protocol the server uses. It's important we
/// keep it "append only" (same with the reply).
pub const Authenticate = struct {
    // The latest uid observed by the client, used for efficient
    // state synchronization.
    max_uid: proto.Uid,
    device_kind: enum(u8) { pc, mobile },
    method: union(Method) {
        login: struct {
            username: []const u8,
            password: []const u8,

            pub const proto_slice_lens = .{
                .username = u16,
                .password = u16,
            };
        },
    },

    pub const Method = enum(u8) {
        login,
    };
};

/// Get information for an invite.
/// Must be sent unauthenticated.
///
/// Response type:
/// - on error: ClientRequestReply
/// - on success: InviteInfoReply
pub const InviteInfo = struct {
    slug: []const u8,

    pub const proto_slice_lens = .{
        .slug = u16,
    };

    pub const Error = enum { invite_invalid, invite_expired };
};

/// Get information for an invite.
/// Must be sent unauthenticated.
///
/// Response type:
/// - on error: ClientRequestReply
/// - on success: HostSync
pub const SignUp = struct {
    invite_slug: []const u8,
    username: []const u8,
    password: []const u8,

    pub const proto_slice_lens = .{
        .invite_slug = u16,
        .username = u16,
        .password = u16,
    };

    pub const Error = enum { invite_invalid, invite_expired, username_duplicate };
};

pub const CallJoin = struct {
    origin: OriginId,
    voice: proto.channel.Id,
    muted: bool,
    deafened: bool,
};

pub const CallUpdate = struct {
    muted: bool,
    deafened: bool,
};

pub const CallShareBegin = struct {
    origin: OriginId,
    kind: proto.media.StreamKind.Video,
    format: proto.media.Format,
    extradata: []const u8,
    pub const proto_slice_lens = .{
        .extradata = u32,
    };
};

pub const CallShareEnd = struct {
    kind: proto.media.StreamKind.Video,
};

pub const CallShareWatch = struct {
    origin: OriginId,
    stream: proto.media.StreamId,
    action: enum(u8) { join, leave },
};

pub const ChatHistoryGet = struct {
    origin: OriginId,
    chat_channel: proto.channel.Id,
    from_uid: proto.Uid,
    direction: Direction,

    pub const Direction = enum(u8) { older, newer };

    pub const Error = enum {
        unknown_channel,
    };
};

pub const ChatTypingNotify = struct {
    channel: proto.channel.Id,
};

pub const ChatMessageSend = struct {
    origin: OriginId,
    channel: proto.channel.Id,
    text: []const u8,

    pub const proto_slice_lens = .{
        .text = u24,
    };

    pub const Error = enum {
        unknown_channel,
        too_long,
    };
};

pub const ChannelCreate = struct {
    origin: OriginId,
    kind: proto.channel.Kind,
    name: []const u8,

    pub const proto_slice_lens = .{
        .name = u16,
    };

    pub const Error = enum(u8) { name_taken };
};

pub const SearchMessages = struct {
    origin: OriginId,
    query: []const u8,

    pub const proto_slice_lens = .{
        .query = u16,
    };
};
