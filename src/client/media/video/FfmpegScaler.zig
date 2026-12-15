//! Performs image scaling and/or format conversion using libswscale. On macOS, the system APIs used
//! for screen/webcam capture also perform scaling, so this API is not needed there.

const FfmpegScaler = @This();

ctx: *c.SwsContext,
src_frame: *c.AVFrame,
dst_frame: *c.AVFrame,
dst_format: OutputFormat,

pub const OutputFormat = enum { nv12_bt709f, bgra8888 };

pub fn init(opts: struct {
    src_width: u32,
    src_height: u32,

    dst_width: u32,
    dst_height: u32,

    dst_format: OutputFormat,
}) error{OutOfMemory}!FfmpegScaler {
    const ctx: *c.SwsContext = c.sws_alloc_context() orelse return error.OutOfMemory;
    errdefer c.sws_freeContext(ctx);

    // We're currently using the system ffmpeg libraries by default, so `ctx.scaler` may not be
    // available (it was only introduced in FFmpeg 9), so use the deprecated flag instead.
    ctx.flags = c.SWS_BILINEAR;
    //ctx.flags = c.SWS_STRICT;

    var src_frame: *c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    errdefer c.av_frame_free(@ptrCast(&src_frame));

    src_frame.width = @intCast(opts.src_width);
    src_frame.height = @intCast(opts.src_height);

    //src_frame.chroma_location = c.AVCHROMA_LOC_LEFT;

    const dst_frame: *c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    errdefer c.av_frame_free(@ptrCast(&dst_frame));

    dst_frame.width = @intCast(opts.dst_width);
    dst_frame.height = @intCast(opts.dst_height);

    //dst_frame.chroma_location = c.AVCHROMA_LOC_LEFT;

    return .{
        .ctx = ctx,
        .src_frame = src_frame,
        .dst_frame = dst_frame,
        .dst_format = opts.dst_format,
    };
}

pub fn deinit(scaler: *FfmpegScaler) void {
    c.av_frame_free(@ptrCast(&scaler.src_frame));
    c.av_frame_free(@ptrCast(&scaler.dst_frame));
    c.sws_freeContext(scaler.ctx);
    scaler.* = undefined;
}

pub fn destBufferSize(scaler: *const FfmpegScaler) u32 {
    const w: u32 = @intCast(scaler.dst_frame.width);
    const h: u32 = @intCast(scaler.dst_frame.height);
    return switch (scaler.dst_format) {
        .nv12_bt709f => w * h + w * h / 2,
        .bgra8888 => w * h * 4,
    };
}

pub fn frame(scaler: *FfmpegScaler, src_image: video.Image, dst_buf: []u8) error{ScaleFail}!video.Image {
    assert(dst_buf.len == scaler.destBufferSize());

    const dst_width: u32 = @intCast(scaler.dst_frame.width);
    const dst_height: u32 = @intCast(scaler.dst_frame.height);

    const dst_image: video.Image = switch (scaler.dst_format) {
        .nv12_bt709f => .{ .in_memory = .{ .nv12 = .{
            .y = dst_buf[0 .. dst_width * dst_height].ptr,
            .cbcr = dst_buf[dst_width * dst_height ..].ptr,
            .y_stride = dst_width,
            .cbcr_stride = dst_width,
            .color = .bt709f,
        } } },
        .bgra8888 => .{ .in_memory = .{ .rgb = .{
            .layout = .bgra8888,
            .pixels = dst_buf.ptr,
            .stride = dst_width * 4,
            .color = .srgb,
        } } },
    };

    ffmpeg.imageToAvFrame(src_image, scaler.src_frame, null);
    ffmpeg.imageToAvFrame(dst_image, scaler.dst_frame, null);

    // At the time of writing, libswscale seems to have a bug when converting between RGB and YUV
    // formats. The ability for libswscale to convert between different color primaries & tranfer
    // functions is relatively new. When you don't specify a transfer function for a frame, it will
    // usually infer the BT.709 transfer function, even for RGB formats where that is almost always
    // incorrect. But libswscale seems to be designed such that it uses the `colorspace` field to
    // infer all information about the RGB<->YUV color conversion, and makes sure that things will
    // generally "just work" if you specify the color spaces correctly. This means that if we
    // *correctly* specify the sRGB transfer function, the gamma gets shifted way off, because we
    // basically end up applying the color transfer conversion twice---once due to the `colorspace`
    // field, and once due to the `color_trc` field). Unfortunately, I'm not sure how much interest
    // there will be in fixing this upstream, since libswscale's ability to convert between transfer
    // functions seems to kind of be a "best-effort" thing. To work around this bug, if we are
    // converting between sRGB and a YUV color space, only specify the color spaces and ranges.
    if (scaler.src_frame.colorspace == c.AVCOL_SPC_RGB and
        scaler.src_frame.color_primaries == c.AVCOL_PRI_BT709 and
        scaler.src_frame.color_trc == c.AVCOL_TRC_IEC61966_2_1 and
        scaler.dst_frame.colorspace != c.AVCOL_SPC_RGB)
    {
        scaler.src_frame.color_primaries = c.AVCOL_PRI_UNSPECIFIED;
        scaler.dst_frame.color_primaries = c.AVCOL_PRI_UNSPECIFIED;
        scaler.src_frame.color_trc = c.AVCOL_TRC_UNSPECIFIED;
        scaler.dst_frame.color_trc = c.AVCOL_TRC_UNSPECIFIED;
    } else if (scaler.dst_frame.colorspace == c.AVCOL_SPC_RGB and
        scaler.dst_frame.color_primaries == c.AVCOL_PRI_BT709 and
        scaler.dst_frame.color_trc == c.AVCOL_TRC_IEC61966_2_1 and
        scaler.src_frame.colorspace != c.AVCOL_SPC_RGB)
    {
        scaler.src_frame.color_primaries = c.AVCOL_PRI_UNSPECIFIED;
        scaler.dst_frame.color_primaries = c.AVCOL_PRI_UNSPECIFIED;
        scaler.src_frame.color_trc = c.AVCOL_TRC_UNSPECIFIED;
        scaler.dst_frame.color_trc = c.AVCOL_TRC_UNSPECIFIED;
    } else if (scaler.src_frame.colorspace != c.AVCOL_SPC_RGB and
        scaler.dst_frame.colorspace != c.AVCOL_SPC_RGB)
    {
        scaler.src_frame.color_primaries = c.AVCOL_PRI_UNSPECIFIED;
        scaler.dst_frame.color_primaries = c.AVCOL_PRI_UNSPECIFIED;
        scaler.src_frame.color_trc = c.AVCOL_TRC_UNSPECIFIED;
        scaler.dst_frame.color_trc = c.AVCOL_TRC_UNSPECIFIED;
    } else if (scaler.src_frame.color_primaries != scaler.dst_frame.color_primaries or
        scaler.src_frame.color_trc != scaler.dst_frame.color_trc)
    {
        // These paths seem to be very slow, let's try to avoid using them.
        @panic("attempted to use slow libswscale path; check performance before bypassing this panic");
    }

    const res = c.sws_scale_frame(scaler.ctx, scaler.dst_frame, scaler.src_frame);
    if (res < 0) {
        std.log.err("sws_scale_frame failed: {s}", .{ffmpeg.err2str(res)});
        return error.ScaleFail;
    }

    return dst_image;
}

const std = @import("std");
const assert = std.debug.assert;

const c = @import("c");

const video = @import("../video.zig");
const ffmpeg = @import("ffmpeg.zig");
