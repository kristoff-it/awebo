const MacOs = @This();

const std = @import("std");
const assert = std.debug.assert;
const awebo = @import("../../../awebo.zig");
const proto = @import("../../../proto.zig");
const media = proto.media;
const Core = @import("../../Core.zig");
const video = @import("../video.zig");

frames: [3]?*video.CoreVideoPixelBuffer,
vc: ?*video.Capture,
manager: *Manager,

pub fn init(macos: *MacOs, core: *Core) void {
    _ = core;
    macos.* = .{
        .frames = @splat(null),
        .vc = null,
        .manager = .init(macos),
    };
}
pub fn deinit(macos: *MacOs, core: *Core) void {
    _ = core;
    for (&macos.frames) |maybe_frame| {
        const frame = maybe_frame orelse continue;
        frame.release();
    }
    macos.manager.deinit();
}
pub const supports_os_picker = true;
pub fn startCapture(macos: *MacOs, core: *Core, vc: *video.Capture) void {
    _ = core;
    macos.vc = vc;
    macos.manager.showOsPicker(vc.active.?.config);
}
pub fn stopCapture(macos: *MacOs, core: *Core, vc: *video.Capture) void {
    assert(vc == macos.vc);
    macos.manager.stopCapture();
    vc.waitToFreeFrames(core.io);
    for (&macos.frames) |*maybe_frame| {
        const frame = maybe_frame.* orelse continue;
        frame.release();
        maybe_frame.* = null;
    }
    macos.vc = null;
}

/// Called by the OS to signal that the stream was interruped externally.
export fn aweboScreenCaptureUpdate(macos: *MacOs) void {
    // TODO
    _ = macos;
}

/// Called by the OS to provide a new frame.
export fn aweboScreenCapturePushFrame(
    macos: *MacOs,
    frame: *video.CoreVideoPixelBuffer,
    ms_since_start: u64,
) void {
    const vc = macos.vc.?;
    const frame_index = vc.writableFrame();
    if (macos.frames[@backingInt(frame_index)]) |old_frame| {
        old_frame.release();
    }
    macos.frames[@backingInt(frame_index)] = frame;
    vc.frames[@backingInt(frame_index)] = .{ .videotoolbox = frame };
    vc.newFrame(frame_index);
    vc.encodeFrame(ms_since_start);
}

const Manager = opaque {
    extern fn screenCaptureManagerInit(os: *MacOs) *Manager;
    extern fn screenCaptureManagerDeinit(*Manager) void;
    extern fn screenCaptureManagerShowPicker(*Manager, u32, u32, u8) void;
    extern fn screenCaptureManagerStopCapture(*Manager) void;

    const init = screenCaptureManagerInit;
    const deinit = screenCaptureManagerDeinit;

    fn showOsPicker(
        manager: *Manager,
        config: proto.media.Config,
    ) void {
        screenCaptureManagerShowPicker(
            manager,
            config.width,
            config.height,
            config.fps,
        );
    }

    const stopCapture = screenCaptureManagerStopCapture;
};
