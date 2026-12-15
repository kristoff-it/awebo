const Caller = @This();

const context = @import("options").context;
const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("../proto.zig");

id: proto.client.Id,
voice: proto.channel.Id,
state: State,

pub const State = struct {
    muted: bool,
    muted_server: bool,
    deafened: bool,
    watching: std.array_hash_map.Auto(proto.media.StreamId, void),
    share: struct {
        screen: ?proto.media.Format,
        camera: ?proto.media.Format,
    },
};
