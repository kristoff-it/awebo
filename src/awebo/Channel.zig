const Channel = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const proto = @import("../proto.zig");

pub const Chat = @import("Channel/Chat.zig");
pub const Voice = @import("Channel/Voice.zig");

id: proto.channel.Id,
name: []const u8,
update_uid: proto.Uid,
privacy: proto.channel.Privacy,
kind: Kind,

/// Number of messages clients will keep in cache per channel
pub const window_size: u32 = std.math.maxInt(WindowSize) + 1;
pub const WindowSize = u6;

pub const Kind = union(proto.channel.Kind) {
    chat: Chat,
    voice: Voice,
};

pub fn deinit(c: *Channel, gpa: Allocator) void {
    gpa.free(c.name);
    switch (c.kind) {
        inline else => |*kind| kind.deinit(gpa),
    }
}

pub fn format(c: Channel, w: *Io.Writer) !void {
    try w.print("Channel(id: {} name: '{s}' kind: {t})", .{
        c.id,
        c.name,
        c.kind,
    });
}
