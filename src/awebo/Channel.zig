const Channel = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const proto = @import("../proto.zig");

pub const MessageWindow = @import("Message/Window.zig");

id: proto.channel.Id,
name: []const u8,
update_uid: proto.Uid,
privacy: proto.channel.Privacy,
kind: Kind,

pub const Kind = union(proto.channel.Kind) {
    chat: struct { messages: MessageWindow = .{} },
    voice,
};

pub fn deinit(c: *Channel, gpa: Allocator) void {
    gpa.free(c.name);
    switch (c.kind) {
        .chat => |*chat| chat.messages.deinit(gpa),
        .voice => {},
    }
}

pub fn format(c: Channel, w: *Io.Writer) !void {
    try w.print("Channel(id: {} name: '{s}' kind: {t})", .{
        c.id,
        c.name,
        c.kind,
    });
}
