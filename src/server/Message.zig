const Message = @This();

pub const Window = @import("Message/Window.zig");

id: proto.message.Id,
origin: u64,
created: proto.Date,
update_uid: ?proto.Uid,
kind: awebo.MessageKind,
author: proto.user.Id,
text: []const u8,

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
const awebo = @import("../awebo.zig");
