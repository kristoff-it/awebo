const Interface = @This();

const std = @import("std");
const assert = std.debug.assert;
const Core = @import("../../Core.zig");
const WebcamCapture = @import("../Webcam.zig");
const video = @import("../video.zig");

manager: *Manager,
wc: *WebcamCapture,
vc: ?*video.Capture,
frames: [3]?*video.CoreVideoPixelBuffer,

pub fn init(i: *Interface, core: *Core, wc: *WebcamCapture) void {
    _ = core;
    i.* = .{
        .manager = .init(),
        .wc = wc,
        .vc = null,
        .frames = @splat(null),
    };
}

pub fn deinit(i: *Interface, core: *Core) void {
    _ = core;
    i.manager.deinit();
}

pub fn discoverDevicesAndListen(i: *Interface, core: *Core, wc: *WebcamCapture) !void {
    _ = core;
    assert(wc == i.wc);
    i.manager.discoverDevicesAndListen(i);
}

pub fn startCapture(i: *Interface, core: *Core, device: ?*WebcamCapture.Device, vc: *video.Capture) !void {
    _ = core;
    i.vc = vc;
    const config = vc.active.?.format.config;
    const id = if (device) |d| d.id.ptr else null;
    const ok = i.manager.start(id, config.width, config.height, config.fps);
    if (!ok) @panic("failed to start macos camera capture");
}

pub fn stopCapture(i: *Interface, core: *Core, vc: *video.Capture) void {
    _ = core;
    _ = vc;
    i.manager.stop();
}

const Manager = opaque {
    extern fn webcamCaptureManagerInit() *Manager;
    const init = webcamCaptureManagerInit;

    extern fn webcamCaptureManagerDeinit(*Manager) void;
    const deinit = webcamCaptureManagerDeinit;

    extern fn webcamCaptureManagerDiscoverDevicesAndListen(*Manager, *Interface) void;
    const discoverDevicesAndListen = webcamCaptureManagerDiscoverDevicesAndListen;

    extern fn webcamCaptureManagerStart(*Manager, id: ?[*:0]const u8, width: c_int, height: c_int, fps: c_int) bool;
    const start = webcamCaptureManagerStart;

    extern fn webcamCaptureManagerStop(*Manager) void;
    const stop = webcamCaptureManagerStop;
};

export fn aweboWebcamUpsert(
    macos: *Interface,
    raw_id: [*:0]const u8,
    raw_name: [*:0]const u8,
    connected: bool,
    camera: extern struct {},
) void {
    _ = camera;
    macos.wc.upsertDevice(std.mem.span(raw_id), std.mem.span(raw_name), connected);
}

export fn aweboWebcamPushFrame(
    macos: *Interface,
    frame: *video.CoreVideoPixelBuffer,
    delta_from_start_ms: u64,
) void {
    const vc = macos.vc.?;
    const frame_index = vc.writableFrame();
    if (macos.frames[@backingInt(frame_index)]) |old_frame| {
        old_frame.release();
    }
    macos.frames[@backingInt(frame_index)] = frame;
    vc.frames[@backingInt(frame_index)] = .{ .videotoolbox = frame };
    vc.newFrame(frame_index);
    vc.encodeFrame(delta_from_start_ms);
}
