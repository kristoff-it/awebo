pub const Id = enum(u64) { _ };

pub const Update = struct {
    id: Id,
    update_uid: proto.Uid,
    name: []const u8,
    privacy: Privacy,
    kind: Kind,

    pub const proto_slice_lens = .{
        .name = u16,
    };
};

pub const Privacy = enum(u8) {
    /// Only the owner, admins and users with the right permession can see this channel / section.
    secret,
    /// All server users can see this channel / section.
    private,
    /// The channel / section is publicly visible on the web.
    public,
};

pub const Kind = enum(u8) { chat, voice };

const proto = @import("../proto.zig");
