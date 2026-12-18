const Message = @This();

pub const Window = @import("Message/Window.zig");

id: proto.message.Id,
origin: u64,
created: proto.Date,
update_uid: ?proto.Uid,
kind: Kind,
author: proto.user.Id,
text: []const u8,

pub const Kind = @import("../awebo.zig").Message.Kind;

pub fn deinit(m: Message, gpa: std.mem.Allocator) void {
    gpa.free(m.text);
}

const std = @import("std");
const Io = std.Io;

const proto = @import("../proto.zig");
