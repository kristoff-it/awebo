const Interface = @This();

const std = @import("std");
const Io = std.Io;
const Core = @import("../../Core.zig");
const WebcamCapture = @import("../Webcam.zig");

const ObjcInterface = opaque {};

ptr: *ObjcInterface,

// See `media/webcam-capture-macos.m`
comptime {
    @export(&WebcamCapture.upsertDeviceC, .{ .linkage = .strong, .name = "aweboWebcamUpsert" });
    @export(&WebcamCapture.framePushC, .{ .linkage = .strong, .name = "aweboWebcamFramePush" });
    @export(&compressedFramePushC, .{ .linkage = .strong, .name = "aweboWebcamCompressedFramePush" });
}

pub const MacOsFrame = @import("../Screen/MacOS.zig").Interface.MacOsFrame;

extern fn webcamCaptureManagerInit() *ObjcInterface;
pub fn init(i: *Interface) void {
    i.ptr = webcamCaptureManagerInit();
}

extern fn webcamCaptureManagerDeinit(*ObjcInterface) void;
pub fn deinit(i: *Interface) void {
    webcamCaptureManagerDeinit(i.ptr);
}

extern fn webcamDiscoverDevicesAndListen(*ObjcInterface, *WebcamCapture) void;
pub fn discoverDevicesAndListen(i: *Interface) !void {
    const wc: *WebcamCapture = @alignCast(@fieldParentPtr("os", i));
    webcamDiscoverDevicesAndListen(i.ptr, wc);
}

extern fn webcamStartCapture(*ObjcInterface, id: ?[*:0]const u8, width: c_int, height: c_int, fps: c_int) bool;
pub fn startCapture(i: *Interface, device: ?*WebcamCapture.Device, width: i32, height: i32, fps: i32) !void {
    const id = if (device) |d| d.id.ptr else null;
    const ok = webcamStartCapture(i.ptr, id, width, height, fps);
    if (!ok) return error.Failed;
}

extern fn webcamStopCapture(*ObjcInterface) void;
pub fn stopCapture(i: *Interface) void {
    webcamStopCapture(i.ptr);
}

fn compressedFramePushC(
    wc: *WebcamCapture,
    data: [*]const u8,
    data_len: u32,
    extradata: [*]const u8,
    extradata_len: u32,
    delta: u32,
) callconv(.c) void {
    const core: *Core = @alignCast(@fieldParentPtr("webcam_capture", wc));
    @import("../Screen.zig").pushPacket(
        core.gpa,
        &wc.sequence,
        &wc.packets,
        .camera,
        data[0..data_len],
        extradata[0..extradata_len],
        delta,
    );
}
