const Encoder = @This();

ctx: *c.AVCodecContext,
frame: *c.AVFrame,
packet: *c.AVPacket,

pub fn init(
    encoder: *Encoder,
    vc: *video.Capture,
    config: proto.media.Config,
    color_repr: video.ColorRepr,
) error{
    OutOfMemory,
    EncoderInitFail,
}!video.Capture.EncoderConfig {
    // disable logging from ffmpeg
    c.av_log_set_level(c.AV_LOG_FATAL);

    for (candidates) |candidate| {
        const codec: *const c.AVCodec = c.avcodec_find_encoder_by_name(candidate.name.ptr) orelse {
            log.debug("unable to find codec '{s}', skipping", .{candidate.name});
            continue;
        };

        var ctx: *c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse
            return error.OutOfMemory;
        errdefer c.avcodec_free_context(@ptrCast(&ctx));

        switch (candidate.pix_fmt) {
            c.AV_PIX_FMT_VAAPI => {
                // var device_ctx: *c.AVBufferRef = undefined;
                // {
                //     const ret = c.av_hwdevice_ctx_create(
                //         @ptrCast(&device_ctx),
                //         c.AV_HWDEVICE_TYPE_VAAPI,
                //         null,
                //         null,
                //         0,
                //     );

                //     if (ret < 0) {
                //         std.log.debug("failed hwdevice ctx init: {s}", .{ffmpeg.err2str(ret)});
                //         return error.EncoderInitFail;
                //     }
                // }

                // const frame_ctx_ref: *c.AVBufferRef = c.av_hwframe_ctx_alloc(device_ctx) orelse
                //     return error.OutOfMemory;

                // const frame_ctx: *c.AVHWFramesContext = @ptrCast(@alignCast(frame_ctx_ref.data));
                // frame_ctx.format = c.AV_PIX_FMT_VAAPI;
                // frame_ctx.sw_format = c.AV_PIX_FMT_NV12;
                // frame_ctx.width = config.width;
                // frame_ctx.height = config.height;
                // frame_ctx.initial_pool_size = 0;
                // const ret = c.av_hwframe_ctx_init(frame_ctx_ref);

                // if (ret < 0) {
                //     std.log.debug("failed hwframes ctx init: {s}", .{ffmpeg.err2str(ret)});
                //     return error.EncoderInitFail;
                // }

                // ctx.hw_frames_ctx = c.av_buffer_ref(frame_ctx_ref);
            },
            else => {},
        }

        ctx.width = @intCast(config.width);
        ctx.height = @intCast(config.height);
        ctx.time_base = .{ .num = 1, .den = config.fps };
        ctx.framerate = .{ .num = config.fps, .den = 1 };
        ctx.pix_fmt = candidate.pix_fmt;
        ctx.flags = c.AV_CODEC_FLAG_LOW_DELAY | c.AV_CODEC_FLAG_GLOBAL_HEADER;
        ctx.flags2 = c.AV_CODEC_FLAG2_FAST;
        ctx.gop_size = config.fps * 2;
        ctx.max_b_frames = 0;

        ffmpeg.populateColorInfo(color_repr, .{
            .range = &ctx.color_range,
            .space = &ctx.colorspace,
            .primaries = &ctx.color_primaries,
            .trc = &ctx.color_trc,
        });

        const target_bitrate: u31 = switch (vc.kind) {
            .camera => 1_000_000,
            .screen => 3_000_000,
        };
        ctx.bit_rate = target_bitrate;
        ctx.rc_max_rate = target_bitrate * 2; // allow spikes, but not by too much
        // This value determines how frequently the encoder will check whether it is hitting the
        // bitrate target. The lower it is, the less the bitrate can fluctuate, but if you set it
        // too low the encoder becomes too constrained. I suspect that keyframes are near-guaranteed
        // not to exceed this size?
        ctx.rc_buffer_size = target_bitrate * 2;

        if (std.mem.eql(u8, candidate.name, "libx264")) {
            const preset: [*:0]const u8 = switch (vc.kind) {
                .camera => "ultrafast",
                .screen => "medium",
            };
            _ = c.av_opt_set(ctx.priv_data, "preset", preset, 0);
            _ = c.av_opt_set(ctx.priv_data, "tune", "zerolatency", 0);
        }

        if (c.avcodec_open2(ctx, codec, null) < 0) {
            log.debug("unable to open codec '{s}', skipping", .{candidate.name});
            continue;
        }

        log.debug("initialized encoder '{s}' ({t}, {d})", .{ candidate.name, candidate.format, candidate.pix_fmt });

        var frame = c.av_frame_alloc() orelse return error.OutOfMemory;
        errdefer c.av_frame_free(@ptrCast(&frame));

        var packet = c.av_packet_alloc() orelse return error.OutOfMemory;
        errdefer c.av_packet_free(@ptrCast(&packet));

        encoder.* = .{ .ctx = ctx, .frame = frame, .packet = packet };
        return .{
            .codec = candidate.format,
            .extradata = ctx.extradata[0..@intCast(ctx.extradata_size)],
        };
    }

    log.err("no suitable codec found", .{});
    return error.EncoderInitFail;
}

pub fn deinit(e: *Encoder) void {
    c.avcodec_free_context(@ptrCast(&e.ctx));
    c.av_packet_free(@ptrCast(&e.packet));
    c.av_frame_free(@ptrCast(&e.frame));
}

pub fn encode(
    e: *Encoder,
    vc: *video.Capture,
    image: video.Image,
    pts_ms: u64,
) error{AlreadyReported}!void {
    e.frame.pts = @intCast(pts_ms);
    e.frame.width = vc.active.?.format.config.width;
    e.frame.height = vc.active.?.format.config.height;
    ffmpeg.imageToAvFrame(image, e.frame, e.ctx.hw_frames_ctx);

    // If any of the following assertions trigger, an input image had a different color
    // representation than was specified in the parameters to `init`.
    assert(e.frame.color_range == e.ctx.color_range);
    assert(e.frame.colorspace == e.ctx.colorspace);
    assert(e.frame.color_primaries == e.ctx.color_primaries);
    assert(e.frame.color_trc == e.ctx.color_trc);

    e.ctx.color_trc = e.frame.color_trc;
    e.ctx.colorspace = e.frame.colorspace;
    e.ctx.color_range = e.frame.color_range;
    {
        // @breakpoint();
        const res = c.avcodec_send_frame(e.ctx, e.frame);
        if (res < 0) {
            log.err("error sending frame: {s}", .{ffmpeg.err2str(res)});
            return error.AlreadyReported;
        }
    }

    {
        const res = c.avcodec_receive_packet(e.ctx, e.packet);
        if (res < 0) {
            switch (res) {
                -@as(c_int, c.EAGAIN) => log.err("frame did not return a packet", .{}),
                else => log.err("error receiving packet: {s}", .{ffmpeg.err2str(res)}),
            }
            return error.AlreadyReported;
        }
    }

    const keyframe = e.packet.flags & c.AV_PKT_FLAG_KEY != 0;
    const data = e.packet.data[0..@intCast(e.packet.size)];
    vc.processEncodedFrame(data, keyframe, pts_ms);
}

const candidates: []const struct {
    name: [:0]const u8,
    format: proto.media.Format.Codec,
    pix_fmt: c.AVPixelFormat,
} = switch (builtin.os.tag) {
    else => @compileError("TODO: define codec candidates for OS"),
    .linux, .windows => &.{
        //av1
        // .{ .name = "av1_nvenc", .format = .av1, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "av1_amf", .format = .av1, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "av1_qsv", .format = .av1, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "av1_vaapi", .format = .av1, .pix_fmt = c.AV_PIX_FMT_VAAPI },
        //hevc
        // .{ .name = "hevc_nvenc", .format = .hevc, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "hevc_amf", .format = .hevc, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "hevc_qsv", .format = .hevc, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "hevc_vaapi", .format = .hevc, .pix_fmt = c.AV_PIX_FMT_VAAPI },
        //h264
        // .{ .name = "h264_nvenc", .format = .h264, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "h264_amf", .format = .h264, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "h264_qsv", .format = .h264, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "h264_vaapi", .format = .h264, .pix_fmt = c.AV_PIX_FMT_VAAPI },
        .{ .name = "libx264", .format = .h264, .pix_fmt = c.AV_PIX_FMT_NV12 },
    },
};

const Core = @import("../../../Core.zig");
const video = @import("../../video.zig");
const proto = @import("../../../../proto.zig");
const ffmpeg = @import("../ffmpeg.zig");

const c = @import("c");

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.@"ffmpeg-encoder");

const builtin = @import("builtin");
