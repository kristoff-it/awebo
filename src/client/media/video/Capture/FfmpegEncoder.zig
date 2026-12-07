const Encoder = @This();

codec: ffmpeg.Codec,
ctx: *c.AVCodecContext,
frame: *c.AVFrame,
packet: *c.AVPacket,

pub fn init(
    encoder: *Encoder,
    vc: *video.Capture,
    config: awebo.protocol.media.Config,
) error{
    OutOfMemory,
    NoSuitableCodec,
    EncoderInitFail,
}!awebo.protocol.media.Format.Codec {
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

        ctx.bit_rate = switch (vc.kind) {
            .camera => 1_500_000,
            .screen => 2_000_000,
        };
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

        log.debug("initialized encoder '{s}' ({t}, {d})", .{ candidate.name, candidate.kind, candidate.pix_fmt });

        var frame = c.av_frame_alloc() orelse return error.OutOfMemory;
        errdefer c.av_frame_free(@ptrCast(&frame));

        var packet = c.av_packet_alloc() orelse return error.OutOfMemory;
        errdefer c.av_packet_free(@ptrCast(&packet));

        encoder.* = .{ .codec = candidate, .ctx = ctx, .frame = frame, .packet = packet };
        return candidate.kind;
    }

    return error.NoSuitableCodec;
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
    e.frame.width = vc.active.?.config.width;
    e.frame.height = vc.active.?.config.height;
    switch (image) {
        .videotoolbox => comptime unreachable,
        .vaapi => |vaapi| {
            e.frame.format = c.AV_PIX_FMT_VAAPI;
            e.frame.data[3] = @ptrCast(vaapi);
            e.frame.buf[0] = c.av_buffer_create(@ptrCast(vaapi), 0, &struct {
                fn noop(_: ?*anyopaque, _: ?[*]u8) callconv(.c) void {}
            }.noop, @ptrCast(vaapi), c.AV_BUFFER_FLAG_READONLY);
            e.frame.hw_frames_ctx = c.av_buffer_ref(e.ctx.hw_frames_ctx);
        },
        .in_memory => |in_memory| switch (in_memory) {
            .yuv => |yuv| {
                e.frame.format = switch (yuv.color) {
                    .bt709v => c.AV_PIX_FMT_YUV420P,
                    .bt709f => c.AV_PIX_FMT_YUVJ420P,
                    else => unreachable,
                };
                e.frame.data[0] = yuv.y;
                e.frame.data[1] = yuv.cb;
                e.frame.data[2] = yuv.cr;
                e.frame.linesize[0] = @intCast(yuv.y_stride);
                e.frame.linesize[1] = @intCast(yuv.cb_stride);
                e.frame.linesize[2] = @intCast(yuv.cr_stride);
            },
            .nv12 => |nv12| {
                e.frame.format = c.AV_PIX_FMT_NV12;
                e.frame.data[0] = nv12.y;
                e.frame.data[1] = nv12.cbcr;
                e.frame.linesize[0] = @intCast(nv12.y_stride);
                e.frame.linesize[1] = @intCast(nv12.cbcr_stride);
            },
            .bgra => |bgra| {
                e.frame.format = c.AV_PIX_FMT_BGRA;
                e.frame.data[0] = bgra.pixels;
                e.frame.linesize[0] = @intCast(bgra.stride);
            },
        },
    }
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
    const extradata = if (keyframe) e.ctx.extradata[0..@intCast(e.ctx.extradata_size)] else &.{};
    const data = e.packet.data[0..@intCast(e.packet.size)];
    vc.processEncodedFrame(.{ .data = data, .extradata = extradata }, pts_ms);
}

const candidates: []const ffmpeg.Codec = switch (builtin.os.tag) {
    else => @compileError("TODO: define codec candidates for OS"),
    .linux, .windows => &.{
        //av1
        // .{ .name = "av1_nvenc", .kind = .av1, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "av1_amf", .kind = .av1, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "av1_qsv", .kind = .av1, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "av1_vaapi", .kind = .av1, .pix_fmt = c.AV_PIX_FMT_VAAPI },
        //hevc
        // .{ .name = "hevc_nvenc", .kind = .hevc, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "hevc_amf", .kind = .hevc, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "hevc_qsv", .kind = .hevc, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "hevc_vaapi", .kind = .hevc, .pix_fmt = c.AV_PIX_FMT_VAAPI },
        //h264
        // .{ .name = "h264_nvenc", .kind = .h264, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "h264_amf", .kind = .h264, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "h264_qsv", .kind = .h264, .pix_fmt = c.AV_PIX_FMT_NV12 },
        // .{ .name = "h264_vaapi", .kind = .h264, .pix_fmt = c.AV_PIX_FMT_VAAPI },
        .{ .name = "libx264", .kind = .h264, .pix_fmt = c.AV_PIX_FMT_NV12 },
    },
};

const Core = @import("../../../Core.zig");
const ffmpeg = @import("../../ffmpeg.zig");
const video = @import("../../video.zig");
const awebo = @import("../../../../awebo.zig");

const c = @import("c");

const std = @import("std");
const log = std.log.scoped(.@"ffmpeg-encoder");

const builtin = @import("builtin");
