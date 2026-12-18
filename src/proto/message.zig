pub const Id = enum(u64) {
    _,
    /// A `message.Id` is actually just the UID of the event which created the message; therefore,
    /// this function returns that underlying `proto.Uid`.
    pub fn uid(id: Id) proto.Uid {
        return @bitCast(id);
    }
};

pub const Update = struct {
    id: Id,
    origin: u64,
    created: proto.Date,
    update_uid: ?proto.Uid,
    kind: Kind,
    author: proto.user.Id,
    text: []const u8,

    pub const proto_slice_lens = .{
        .text = u24,
    };
};

pub const Kind = enum(u8) {
    chat,
    /// For example a "5 messages moved to another channel" type of stuff
    system,
};

const std = @import("std");
const proto = @import("../proto.zig");
