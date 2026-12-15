/// - u26 max 67_108_864 users per server
/// - u4 max 16 clients connected
/// - u2 max 4 media streams (cam, voice, screenshare, screenshare audio)
pub const Id = enum(u26) {
    invalid = 0,
    _,

    pub fn format(id: Id, w: *Io.Writer) !void {
        try w.print("{d}", .{@backingInt(id)});
    }
};

/// Permission baseline for this user.
/// Banned users must fail all permission checks.
/// Users must be subject to default permissions and cooldowns, which can be tweaked at runtime via database entries.
/// Owner and Admins must pass all permission checks and must not be subject to any cooldown limitation.
/// Owner and Admins can access the moderator panel and the admin panel.
/// Moderators can access the moderator panel and moderator operations (e.g. 'ban user').
/// Admins can demote moderators and other admins, but not the owner.
/// There can only be one owner.
pub const Power = enum(u8) {
    banned,
    user,
    moderator,
    admin,
    owner,
};

pub const Update = struct {
    id: Id,
    update_uid: proto.Uid,
    created: proto.Date,
    invited_by: ?Id,
    power: Power,
    handle: []const u8,
    display_name: []const u8,
    avatar: []const u8,

    pub const proto_slice_lens = .{
        .handle = u16,
        .display_name = u16,
        .avatar = u16,
    };
};

const std = @import("std");
const Io = std.Io;

const proto = @import("../proto.zig");
