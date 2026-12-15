const User = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const context = @import("options").context;
const proto = @import("../proto.zig");

id: proto.user.Id,
created: proto.Date,
update_uid: proto.Uid,
invited_by: ?proto.user.Id,
power: proto.user.Power,
handle: []const u8,
display_name: []const u8,
avatar: []const u8,
server: switch (context) {
    .server => ServerOnly,
    .client => struct {},
} = .{},

pub const ServerOnly = struct {
    pswd_hash: []const u8 = undefined,

    fn deinit(self: @This(), gpa: Allocator) void {
        gpa.free(self.pswd_hash);
    }
};

pub fn deinit(u: User, gpa: Allocator) void {
    gpa.free(u.handle);
    gpa.free(u.display_name);
    // gpa.free(u.avatar);

    switch (context) {
        .client => {},
        .server => u.server.deinit(gpa),
    }
}

pub fn format(user: *const User, w: *Io.Writer) !void {
    try w.print(
        "User(id: {} power: {} invited_by: {?} handle: '{s}' display_name: '{s}')",
        .{ user.id, user.power, user.invited_by, user.handle, user.display_name },
    );
}
