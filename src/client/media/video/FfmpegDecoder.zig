const Decoder = @This();

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const proto = @import("../../../proto.zig");
const media = proto.media;
const log = std.log.scoped(.@"ffmpeg-decoder");
const video = @import("../video.zig");
const ffmpeg = @import("ffmpeg.zig");

const c = @import("c");

ctx: *c.AVCodecContext,
packet: *c.AVPacket,

/// `avframe.data[0..3]` are the plane pointers (Y, U, V for YUV formats).
/// `avframe.linesize[0..3]` are the row strides in bytes.
/// `avframe.width` / `frame.height` / `frame.format` (AVPixelFormat)
/// describe the image layout.
pub const Frame = struct {
    avframe: *c.AVFrame,

    pub fn create() error{OutOfMemory}!Frame {
        const avframe = c.av_frame_alloc() orelse return error.OutOfMemory;
        return .{ .avframe = avframe };
    }

    pub fn destroy(f: *Frame) void {
        var avframe: ?*c.AVFrame = f.avframe;
        c.av_frame_free(&avframe);
        assert(avframe == null);
        f.* = undefined;
    }

    pub fn width(f: Frame) u32 {
        return @intCast(f.avframe.width);
    }
    pub fn height(f: Frame) u32 {
        return @intCast(f.avframe.height);
    }
    pub fn image(f: Frame) video.Image {
        return ffmpeg.imageFromAvFrame(f.avframe);
    }
};

pub fn init(
    gpa: Allocator,
    config: proto.media.Config,
    codec: video.Codec,
    extradata: []const u8,
) error{ OutOfMemory, DecoderInitFail }!Decoder {
    _ = gpa;

    var packet: *c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
    errdefer c.av_packet_free(@ptrCast(&packet));

    // Setting .buf = null tells FFmpeg the packet does not own its data,
    // so it won't try to call av_buffer_unref on it.
    packet.buf = null;

    const codec_id: c_uint = switch (codec) {
        .h264 => c.AV_CODEC_ID_H264,
        .hevc => c.AV_CODEC_ID_HEVC,
        .av1 => c.AV_CODEC_ID_AV1,
        .mjpeg => c.AV_CODEC_ID_MJPEG,
    };
    const avcodec = c.avcodec_find_decoder(codec_id) orelse {
        log.err("unable to find decoder for format '{t}'", .{codec});
        return error.DecoderInitFail;
    };

    var ctx: *c.AVCodecContext = c.avcodec_alloc_context3(avcodec) orelse {
        return error.OutOfMemory;
    };
    errdefer c.avcodec_free_context(@ptrCast(&ctx));

    // var hw_device_ctx: c.AVBufferRef = undefined;
    // const ret = c.av_hwdevice_ctx_create(&hw_device_ctx, c.HW_DEVICE_TYPE, null, null);
    // if (ret < 0) {
    //     log.debug(
    //         "unable to create hw device for decoding, fallback to software: '{s}'",
    //         .{c.av_err2str(ret)},
    //     );
    // } else {
    //     ctx.hw_device_ctx = c.av_buffer_ref(hw_device_ctx);
    //     ctx.get_format = &get_format;
    //     ctx.extra_hw_frames = 3;
    // }

    ctx.width = config.width;
    ctx.height = config.height;
    ctx.framerate = .{ .num = config.fps, .den = 1 };

    // `AV_CODEC_FLAG_OUTPUT_CORRUPT` tells the codec to deliver frames even when it knows them to
    // be broken. We want this because we will inevitably send the decoder corrupt packets in some
    // cases, and we just want to do the best we can with them!
    ctx.flags = c.AV_CODEC_FLAG_LOW_DELAY | c.AV_CODEC_FLAG_OUTPUT_CORRUPT;

    // `AV_CODEC_FLAG2_FAST` allows non-spec-compliant tricks to speed up decoding.
    ctx.flags2 = c.AV_CODEC_FLAG2_FAST;

    // These flags enable different methods of concealing errors in the input. The `ffmpeg` CLI
    // defaults to `FF_EC_GUESS_MVS | FF_EC_DEBLOCK` for this field (whereas libavcodec leaves it
    // zeroed so it's up to us to set it).
    //
    // `FF_EC_GUESS_MVS` is documented as being slow, so we do not use it (we have a deadline!).
    //
    // `FF_EC_DEBLOCK` attempts to filter out macroblock artifacts, which sounds useful.
    //
    // `FF_EC_FAVOR_INTER` I don't yet understand so don't know if we should be using it. TODO: investigate!
    ctx.error_concealment = c.FF_EC_DEBLOCK;

    ctx.thread_type = c.FF_THREAD_SLICE;
    ctx.thread_count = 8;

    const wide_extradata: [*]u8 = @ptrCast(c.av_mallocz(extradata.len + c.AV_INPUT_BUFFER_PADDING_SIZE) orelse {
        return error.OutOfMemory;
    });
    errdefer c.av_free(wide_extradata);

    @memcpy(wide_extradata[0..extradata.len], extradata);
    ctx.extradata = wide_extradata;
    ctx.extradata_size = @intCast(extradata.len);

    std.log.debug("open start", .{});
    {
        const ret = c.avcodec_open2(ctx, avcodec, null);
        if (ret < 0) {
            log.debug(
                "unable to open decoder: '{s}'",
                .{ffmpeg.err2str(ret)},
            );
            return error.DecoderInitFail;
        }
    }
    // var pixel_format = codec_ctx.codec[0].pix_fmts;
    // log.debug("ffmpeg codec array @{*}", .{pixel_format});
    // while (pixel_format.* != c.AV_PIX_FMT_NONE) : (pixel_format += 1) {
    //     log.debug("ffmpeg codec support @{*}", .{pixel_format});
    //     log.debug("ffmpeg codec support: {s}", .{c.av_get_pix_fmt_name(pixel_format.*)});
    // }

    return .{
        .ctx = ctx,
        .packet = packet,
    };
}

pub fn deinit(d: *Decoder, gpa: Allocator) void {
    _ = gpa;
    c.av_packet_free(@ptrCast(&d.packet));
    c.avcodec_free_context(@ptrCast(&d.ctx)); // also frees extradata
}

pub fn reset(d: *Decoder) void {
    c.avcodec_flush_buffers(d.ctx);
}

pub fn decodeFrame(
    d: *Decoder,
    dest_frame: *Frame,
    data: []const u8,
    force_color_repr: ?video.ColorRepr,
    gpa: Allocator,
) error{ OutOfMemory, RetryableFailure }!void {
    _ = gpa;

    d.packet.data = @constCast(data.ptr);
    d.packet.size = @intCast(data.len);

    switch (c.avcodec_send_packet(d.ctx, d.packet)) {
        0 => {},
        1...std.math.maxInt(c_int) => unreachable, // this function always returns 0 on success
        -@as(c_int, c.EINVAL) => unreachable, // our usage is valid
        -@as(c_int, c.ENOMEM) => {
            log.warn("avcodec_send_packet returned AVERROR(ENOMEM)", .{});
            return error.OutOfMemory;
        },
        -@as(c_int, c.EAGAIN) => {
            log.warn("avcodec_send_packet returned AVERROR(EAGAIN)", .{});
            return error.RetryableFailure;
        },
        c.AVERROR_EOF => {
            log.warn("avcodec_send_packet returned AVERROR_EOF", .{});
            return error.RetryableFailure;
        },
        else => |ret| {
            log.warn("avcodec_send_packet failed with decoding error '{d}'", .{ret});
            return error.RetryableFailure;
        },
    }

    switch (c.avcodec_receive_frame(d.ctx, dest_frame.avframe)) {
        0 => {},
        1...std.math.maxInt(c_int) => unreachable, // this function always returns 0 on success
        -@as(c_int, c.EINVAL) => unreachable, // our usage is valid
        -@as(c_int, c.EAGAIN) => {
            log.warn("avcodec_receive_frame returned AVERROR(EAGAIN)", .{});
            return error.RetryableFailure;
        },
        c.AVERROR_EOF => {
            log.warn("avcodec_receive_frame returned AVERROR_EOF", .{});
            return error.RetryableFailure;
        },
        else => |ret| {
            log.warn("avcodec_receive_frame failed with decoding error '{d}'", .{ret});
            return error.RetryableFailure;
        },
    }

    if (force_color_repr) |color_repr| {
        ffmpeg.populateColorInfo(color_repr, .{
            .range = &d.ctx.color_range,
            .space = &d.ctx.colorspace,
            .primaries = &d.ctx.color_primaries,
            .trc = &d.ctx.color_trc,
        });
    } else {
        // I'm not sure if all codecs copy these fields over to the frame after populating them on the
        // codec context, so let's do it here just to be safe.
        dest_frame.avframe.color_range = d.ctx.color_range;
        dest_frame.avframe.colorspace = d.ctx.colorspace;
        dest_frame.avframe.color_primaries = d.ctx.color_primaries;
        dest_frame.avframe.color_trc = d.ctx.color_trc;
    }
}
