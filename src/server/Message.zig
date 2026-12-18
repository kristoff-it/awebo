const Message = @This();

pub const Window = @import("Message/Window.zig");

id: proto.message.Id,
origin: u64,
created: proto.Date,
update_uid: ?proto.Uid,
kind: Kind,
author: proto.user.Id,
text: []const u8,

pub const Kind = enum(u8) {
    chat = @backingInt(proto.message.Kind.chat),
    // For example a "5 messages moved to another channel" type of stuff
    system = @backingInt(proto.message.Kind.system),
    // client-only, used to mark a missing piece of chat history
    // - older: missing messages with < uid
    // - newer: missing messages with > uid
    missing_messages_older,
    missing_messages_newer,

    pub fn fromProto(k: proto.message.Kind) Kind {
        return @bitCast(k);
    }
    pub fn toProto(k: Kind) ?proto.message.Kind {
        return switch (k) {
            .chat,
            .system,
            => @bitCast(k),

            .missing_messages_older,
            .missing_messages_newer,
            => null,
        };
    }
};

pub fn deinit(m: Message, gpa: std.mem.Allocator) void {
    gpa.free(m.text);
}

pub fn format(msg: *const Message, w: *Io.Writer) !void {
    try w.print("Message(id: {} origin: {} created: {f} author: {}  text: '{s}')", .{
        msg.id, msg.origin, msg.created, msg.author, msg.text,
    });
}

const std = @import("std");
const Io = std.Io;

const proto = @import("../proto.zig");
