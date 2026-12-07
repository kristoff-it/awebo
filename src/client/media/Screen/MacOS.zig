const MacOS = @This();

const std = @import("std");
const assert = std.debug.assert;
const awebo = @import("../../../awebo.zig");
const media = awebo.protocol.media;
const Core = @import("../../Core.zig");
const VideoStream = @import("../VideoStream.zig");
const VideoCapture = @import("../VideoCapture.zig");

core: *Core,
frames: [3]?*MacOsFrame,
vc: ?*VideoCapture,
manager: *Manager,

pub fn init(macos: *MacOS, core: *Core) void {
    macos.* = .{
        .core = core,
        .frames = @splat(null),
        .vc = null,
        .manager = .init(macos),
    };
}
pub fn deinit(macos: *MacOS, core: *Core) void {
    assert(core == macos.core);
    for (&macos.frames) |maybe_frame| {
        const frame = maybe_frame orelse continue;
        frame.release();
    }
    macos.interface.deinit();
}
pub const supports_os_picker = true;
pub fn startCapture(macos: *MacOS, core: *Core, vc: *VideoCapture) void {
    assert(core == macos.core);
    macos.manager.showOsPicker(vc.active.?.config, vc.active.?.encoder.codec.pixFmtToImageKind());
}
pub fn stopCapture(macos: *MacOS, core: *Core, vc: *VideoCapture) void {
    assert(core == macos.core);
    assert(vc == macos.vc);
    macos.manager.stopCapture();
    vc.waitToFreeFrames(macos.core.io);
    for (macos.frames) |*maybe_frame| {
        const frame = maybe_frame.* orelse continue;
        frame.release();
        maybe_frame.* = null;
    }
    macos.vc = null;
}

const MacOsFrame = opaque {
    extern fn frameRelease(*MacOsFrame) void;
    fn release(f: *MacOsFrame) void {
        frameRelease(f);
    }

    const RawImage = extern struct {
        width: u32,
        height: u32,
        ptr1: ?*anyopaque,
        ptr2: ?*anyopaque,
        ptr3: ?*anyopaque,
        stride1: u32,
        stride2: u32,
        stride3: u32,
        kind: VideoStream.ImageKind,
    };
    extern fn frameGetImage(*MacOsFrame) RawImage;
    fn previewImage(f: *MacOsFrame) VideoStream.Image {
        const raw = frameGetImage(f);
        return switch (raw.kind) {
            .videotoolbox => unreachable,
            .vaapi => unreachable,
            .nv12 => .{ .nv12 = .{
                .width = raw.width,
                .height = raw.height,
                .y = @ptrCast(raw.ptr1),
                .y_stride = raw.stride1,
                .cbcr = @ptrCast(raw.ptr2),
                .cbcr_stride = raw.stride2,
                .color = .bt709f,
            } },
            .yuv => .{ .yuv = .{
                .width = raw.width,
                .height = raw.height,
                .y = @ptrCast(raw.ptr1),
                .y_stride = raw.stride1,
                .cb = @ptrCast(raw.ptr2),
                .cb_stride = raw.stride2,
                .cr = @ptrCast(raw.ptr3),
                .cr_stride = raw.stride2,
                .color = .bt709f,
            } },
            .bgra => .{ .bgra = .{
                .width = raw.width,
                .height = raw.height,
                .pixels = @ptrCast(raw.ptr1),
                .stride = raw.stride1,
            } },
        };
    }
};

/// Called by the OS to signal that the stream was interruped externally.
export fn aweboScreenCaptureUpdate(macos: *MacOS) void {
    // TODO
    _ = macos;
}

/// Called by the OS to provide a new frame.
export fn aweboScreenCapturePushFrame(
    macos: *MacOS,
    frame: *MacOsFrame,
    delta_from_start_ms: u64,
) void {
    const vc = macos.vc.?;
    const frame_index = vc.writableFrame();
    if (macos.frames[@backingInt(frame_index)]) |old_frame| {
        old_frame.release();
    }
    macos.frames[@backingInt(frame_index)] = frame;
    vc.frames[@backingInt(frame_index)] = .{
        .preview = frame.previewImage(),
        .encode = .{ .videotoolbox = .{
            .width = vc.active.?.config.width,
            .height = vc.active.?.config.height,
            .ptr = frame,
        } },
    };
    vc.newFrame(frame_index);
    vc.encodeFrame(macos.core, .screen, delta_from_start_ms);
}

/// See 'media/screen-share-macos.m'
const Manager = opaque {
    extern fn screenCaptureManagerInit(os: *MacOS) *Manager;
    extern fn screenCaptureManagerDeinit(*Manager) void;
    extern fn screenCaptureManagerShowPicker(*Manager, u32, u32, u8, VideoStream.ImageKind) void;
    extern fn screenCaptureManagerStopCapture(*Manager) void;

    const init = screenCaptureManagerInit;
    const deinit = screenCaptureManagerDeinit;

    fn showOsPicker(
        manager: *Manager,
        config: awebo.protocol.media.Config,
        img_kind: VideoStream.ImageKind,
    ) void {
        screenCaptureManagerShowPicker(
            manager,
            config.width,
            config.height,
            config.fps,
            img_kind,
        );
    }

    const stopCapture = screenCaptureManagerStopCapture;
};
