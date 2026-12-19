const Encoder = @This();

vc: *video.Capture,
manager: *Manager,

pub fn init(
    encoder: *Encoder,
    vc: *video.Capture,
    config: proto.media.Config,
    color_repr: video.ColorRepr,
) error{EncoderInitFail}!video.Capture.EncoderConfig {
    var codec: c.CMVideoCodecType = undefined;
    var extradata_ptr: [*]const u8 = undefined;
    var extradata_len: u32 = undefined;
    const manager = Manager.init(encoder, &.{
        .width = config.width,
        .height = config.height,
        .fps = config.fps,
        .bit_rate = switch (vc.kind) {
            .camera => 1_000_000,
            .screen => 3_000_000,
        },
        .color_repr = switch (color_repr) {
            .rgb => @panic("requested unimplemented RGB color repr from VideoToolbox encoder"),
            .yuv => |yuv| switch (yuv) {
                .bt601v, .bt601f => .bt601,
                .bt709v, .bt709f => .bt709,
                else => @panic("requested unimplemented non-BT.601 YUV color repr from VideoToolbox encoder"),
            },
        },
    }, &codec, &extradata_ptr, &extradata_len) orelse {
        return error.EncoderInitFail;
    };
    errdefer manager.deinit();

    encoder.* = .{
        .vc = vc,
        .manager = manager,
    };

    return .{
        .codec = switch (codec) {
            c.kCMVideoCodecType_H264 => .h264,
            c.kCMVideoCodecType_HEVC => .hevc,
            else => std.debug.panic("unhandled codec from videotoolbox encoder: {d}", .{codec}),
        },
        .extradata = extradata_ptr[0..extradata_len],
    };
}

pub fn deinit(e: *Encoder) void {
    e.manager.deinit();
}

pub fn encode(
    e: *Encoder,
    vc: *video.Capture,
    img: video.Image,
    pts_ms: u64,
) error{AlreadyReported}!void {
    assert(vc == e.vc);
    const pixel_buffer = img.videotoolbox;
    e.manager.frame(pixel_buffer, pts_ms);
}

const Manager = opaque {
    const Config = extern struct {
        width: u32,
        height: u32,
        fps: u32,
        bit_rate: u32,
        color_repr: enum(u8) {
            bt601 = 0,
            bt709 = 1,
        },
    };

    extern fn encoderManagerInit(*Encoder, *const Config, *c.CMVideoCodecType, *[*]const u8, *u32) ?*Manager;
    const init = encoderManagerInit;

    extern fn encoderManagerDeinit(*Manager) void;
    const deinit = encoderManagerDeinit;

    extern fn encoderManagerFrame(*Manager, *video.CoreVideoPixelBuffer, pts_ms: u64) void;
    const frame = encoderManagerFrame;
};

export fn aweboProcessEncodedFrame(
    encoder: *Encoder,
    data_ptr: [*]const u8,
    data_len: u32,
    pts_ms: u64,
    keyframe: bool,
) void {
    const data = data_ptr[0..data_len];
    encoder.vc.processEncodedFrame(data, keyframe, pts_ms);
}

const Core = @import("../../../Core.zig");
const video = @import("../../video.zig");
const proto = @import("../../../../proto.zig");

const c = @import("c");

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.@"videotoolbox-encoder");

const builtin = @import("builtin");
