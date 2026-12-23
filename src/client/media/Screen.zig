const ScreenCapture = @This();

const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const proto = @import("../../proto.zig");
const Core = @import("../Core.zig");
const video = @import("video.zig");

// This is where we might want to store state such as an array list of
// ScreenCapture sources in case that we can't rely on an OS-provided
// picker.
// windows: []Window
// displays: []Display

vc: video.Capture,
os: Os,

const Os = switch (builtin.target.os.tag) {
    .macos => @import("Screen/MacOs.zig"),
    .linux => @import("Screen/Wayland.zig"),
    else => struct {
        pub fn init(_: *Os, _: *Core) void {}
        pub fn deinit(_: *Os, _: *Core) void {}

        pub const supports_os_picker = false;

        pub fn startCapture(_: *Os, _: *Core, _: *video.Capture, _: usize) !void {}
        pub fn stopCapture(_: *Os, _: *Core, _: *video.Capture) void {}
    },
};

pub const supports_os_picker: bool = Os.supports_os_picker;

pub fn init(sc: *ScreenCapture, core: *Core) void {
    const gpa = core.gpa;
    sc.* = .{
        .vc = .init(.screen, core),
        .os = undefined,
    };
    sc.os.init(core);
    sc.vc.packets.prepareBuffers(gpa, 200_000) catch |err| switch (err) {
        error.OutOfMemory => @panic("oom"),
    };
}

pub fn deinit(sc: *ScreenCapture, core: *Core) void {
    sc.os.deinit(core);
    sc.vc.deinit(core.gpa);
}

pub fn startCapture(
    sc: *ScreenCapture,
    core: *Core,
    config: proto.media.Config,
    display_index: ?u32,
) (Allocator.Error || Io.ConcurrentError || error{EncoderInitFail})!struct {
    format: proto.media.Format,
    extradata: []const u8,
} {
    const codec_config = try sc.vc.start(config);
    if (supports_os_picker) {
        assert(display_index == null);
        try sc.os.startCapture(core, &sc.vc);
    } else {
        try sc.os.startCapture(core, &sc.vc, display_index.?);
    }
    return .{
        .format = .{ .config = config, .codec = codec_config.codec },
        .extradata = codec_config.extradata,
    };
}

pub fn stopCapture(sc: *ScreenCapture, core: *Core) void {
    std.log.debug("stop screen capture requested", .{});
    sc.os.stopCapture(core, &sc.vc);
    sc.vc.stop();
    std.log.debug("screen capture canceled", .{});
}
