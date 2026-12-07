const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const awebo = @import("../../awebo.zig");
const media = awebo.protocol.media;
const log = std.log.scoped(.@"ffmpeg-decoder");
const video = @import("video.zig");

pub const c = @import("c");

/// Concrete codec implementation being used in a video stream.
pub const Codec = struct {
    name: [:0]const u8,
    /// The protocol-level codec tag which will be used by other clients to
    /// decode the stream (likely using a different concrete implementation
    /// of the same codec).
    kind: media.Format.Codec,

    /// Preferred pixel format by the codec which will then be used:
    /// - as input from camera/screen capture in case of encoding
    /// - as output to be rendered in case of decoding
    /// This value is hardcoded manually and chosen by crossreferencing the
    /// capabilities of each codec implementation (by reading ffmpeg source
    /// code) and what other subsystems are capable of outputting and/or
    /// rendering.
    /// For example ScreenCaptureKit on macOS can only output NV12
    /// (biplanar 4:2:0 YUV) so this pixel format will be preferred over,
    /// say, 3-planar YUV even if this format is listed above NV12 in
    /// ffmpeg.
    pix_fmt: c.AVPixelFormat,
};

pub const Decoder = struct {
    video_stream: *video.Stream,
    ctx: ?*c.AVCodecContext,
    packet: *c.AVPacket,
    /// Triple buffering: with 3 frames, the frontend can use a frame while the decoder is decoding
    /// into one, while the frontend can still get a new front frame at any time (without tearing).
    frames: [3]Frame,

    frame_indices: std.atomic.Value(packed struct(u8) {
        /// Index into `frames` of the frame which is currently being drawn to the screen and which
        /// therefore must not be clobbered by the decoder.
        ///
        /// `.none` means there is no decoded frame available yet.
        front: FrameIndex,
        /// Index into `frames` of the frame which was most recently decoded. This frame is not
        /// being written to by the decoder so is able to become the `front_frame`.
        ///
        /// `.none` means there is no decoded frame available yet.
        latest: FrameIndex,
        _: u4 = 0,
    }),

    const FrameIndex = enum(u2) { none = 3, _ };

    /// Called by the UI thread to update a texture with this frame.
    pub fn getFrontFrame(d: *Decoder) ?video.Stream.Frame {
        // Set `front` to the most recently rendered frame.
        var prev = d.frame_indices.load(.monotonic);
        while (prev.front != prev.latest) {
            prev = d.frame_indices.cmpxchgWeak(prev, .{
                .front = prev.latest,
                .latest = prev.latest,
            }, .acq_rel, .monotonic) orelse .{
                .front = prev.latest,
                .latest = prev.latest,
            };
        }
        const frame: *Frame = switch (prev.front) {
            .none => return null,
            _ => |i| &d.frames[@backingInt(i)],
        };
        return .{
            .width = @intCast(frame.avframe.width),
            .height = @intCast(frame.avframe.height),
            .image = frame.getImage(),
        };
    }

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

        fn getImage(f: Frame) video.Image {
            return switch (f.avframe.format) {
                c.AV_PIX_FMT_YUV420P, c.AV_PIX_FMT_YUVJ420P => .{ .in_memory = .{ .yuv = .{
                    .y = @ptrCast(f.avframe.data[0]),
                    .cb = @ptrCast(f.avframe.data[1]),
                    .cr = @ptrCast(f.avframe.data[2]),
                    .y_stride = @intCast(f.avframe.linesize[0]),
                    .cb_stride = @intCast(f.avframe.linesize[1]),
                    .cr_stride = @intCast(f.avframe.linesize[2]),
                    .color = if (f.avframe.format == c.AV_PIX_FMT_YUV420P) .bt709v else .bt709f,
                } } },
                c.AV_PIX_FMT_BGRA => .{ .in_memory = .{ .bgra = .{
                    .pixels = @ptrCast(f.avframe.data[0]),
                    .stride = @intCast(f.avframe.linesize[0]),
                } } },
                else => |pix_fmt| {
                    std.debug.panic("found unexpected pix fmt: '{s}'\n", .{
                        c.av_get_pix_fmt_name(pix_fmt),
                    });
                },
            };
        }
    };

    pub fn init(vs: *video.Stream) error{OutOfMemory}!Decoder {
        var packet: *c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
        errdefer c.av_packet_free(@ptrCast(&packet));

        // Setting .buf = null tells FFmpeg the packet does not own its data,
        // so it won't try to call av_buffer_unref on it.
        packet.buf = null;

        var frame0: Frame = try .create();
        errdefer frame0.destroy();

        var frame1: Frame = try .create();
        errdefer frame1.destroy();

        var frame2: Frame = try .create();
        errdefer frame2.destroy();

        return .{
            .video_stream = vs,
            .ctx = null,
            .packet = packet,
            .frames = .{ frame0, frame1, frame2 },
            .frame_indices = .init(.{ .front = .none, .latest = .none }),
        };
    }

    fn start(d: *Decoder, data: []const u8) error{ OutOfMemory, NoSuitableCodec }!void {
        assert(d.ctx == null);

        const extradata_size: usize = media.read.int(u16, data.ptr[@sizeOf(u32)..][0..@sizeOf(u16)]);
        const extradata = data[@sizeOf(u32) + @sizeOf(u16) ..][0..extradata_size];

        const codec_id: c_uint = switch (d.video_stream.format.codec) {
            .h264 => c.AV_CODEC_ID_H264,
            .hevc => c.AV_CODEC_ID_HEVC,
            .av1 => c.AV_CODEC_ID_AV1,
        };
        const codec = c.avcodec_find_decoder(codec_id) orelse {
            log.debug("unable to find decoder '{t}'", .{d.video_stream.format.codec});
            return error.NoSuitableCodec;
        };

        var ctx: *c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse
            return error.OutOfMemory;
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

        ctx.width = @intCast(d.video_stream.format.config.width);
        ctx.height = @intCast(d.video_stream.format.config.height);
        ctx.framerate = .{ .num = @intCast(d.video_stream.format.config.fps), .den = 1 };
        ctx.pix_fmt = c.AV_PIX_FMT_YUV420P;

        ctx.flags = c.AV_CODEC_FLAG_LOW_DELAY;
        ctx.flags2 = c.AV_CODEC_FLAG2_FAST;
        ctx.thread_type = c.FF_THREAD_SLICE;
        ctx.thread_count = 8;

        const wide_extradata = c.av_mallocz(extradata_size + c.AV_INPUT_BUFFER_PADDING_SIZE) orelse
            return error.OutOfMemory;
        ctx.extradata = @ptrCast(wide_extradata);
        ctx.extradata_size = @intCast(extradata_size);
        @memcpy(ctx.extradata, extradata);

        std.log.debug("open start", .{});
        {
            const ret = c.avcodec_open2(ctx, codec, null);
            if (ret < 0) {
                log.debug(
                    "unable to open decoder: '{s}'",
                    .{err2str(ret)},
                );
                return error.NoSuitableCodec;
            }
        }

        // var pixel_format = codec_ctx.codec[0].pix_fmts;
        // log.debug("ffmpeg codec array @{*}", .{pixel_format});
        // while (pixel_format.* != c.AV_PIX_FMT_NONE) : (pixel_format += 1) {
        //     log.debug("ffmpeg codec support @{*}", .{pixel_format});
        //     log.debug("ffmpeg codec support: {s}", .{c.av_get_pix_fmt_name(pixel_format.*)});
        // }

        d.ctx = ctx;
    }

    pub fn deinit(d: *Decoder) void {
        for (&d.frames) |*frame| frame.destroy();
        c.av_packet_free(@ptrCast(&d.packet));
        if (d.ctx != null) {
            c.avcodec_free_context(&d.ctx); // also frees extradata
        }
    }

    pub fn reset(d: *Decoder) void {
        if (d.ctx != null) {
            c.avcodec_free_context(&d.ctx); // also frees extradata
            d.ctx = null;
        }
    }

    pub fn decodeFrame(d: *Decoder, framed_data: []const u8, keyframe: bool) !u32 {
        if (d.ctx == null) {
            assert(keyframe);
            try d.start(framed_data);
        }

        const delta: u32 = media.read.int(u32, framed_data[0..@sizeOf(u32)]);
        const extradata_size = media.read.int(u16, framed_data[@sizeOf(u32)..][0..@sizeOf(u16)]);
        const encoded = framed_data[@sizeOf(u32) + @sizeOf(u16) + extradata_size ..];

        // std.log.debug("keyframe: {} extradata_size: {}", .{ keyframe, extradata_size });
        // if (extradata_size > 0) std.log.debug("decoding frame - extradata: [{x}]", .{
        //     framed_data[@sizeOf(u32) + @sizeOf(u16) ..][0..extradata_size],
        // });

        d.packet.data = @constCast(encoded.ptr);
        d.packet.size = @intCast(encoded.len);

        var ret = c.avcodec_send_packet(d.ctx, d.packet);
        if (ret < 0) return error.SendPacketFailed;

        var prev_frame_indices = d.frame_indices.load(.acquire);
        const frame_index: FrameIndex = frame: {
            const front = @backingInt(prev_frame_indices.front);
            const latest = @backingInt(prev_frame_indices.latest);
            if (front != 0 and latest != 0) break :frame @fromBackingInt(0);
            if (front != 1 and latest != 1) break :frame @fromBackingInt(1);
            if (front != 2 and latest != 2) break :frame @fromBackingInt(2);
            unreachable; // i'm no mathematician but i don't think `{front,latest}` can be a superset of `{0,1,2}`
        };

        ret = c.avcodec_receive_frame(d.ctx, d.frames[@backingInt(frame_index)].avframe);
        if (ret < 0) {
            const averror_eagain = -@as(c_int, c.EAGAIN);
            if (ret == averror_eagain) return error.NeedMoreData;
            if (ret == c.AVERROR_EOF) return error.EndOfStream;
            return error.ReceiveFrameFailed;
        }

        // Make the frame available by updating `frame_indices.latest`
        while (d.frame_indices.cmpxchgWeak(prev_frame_indices, .{
            .front = prev_frame_indices.front,
            .latest = frame_index,
        }, .release, .monotonic)) |new_frame_indices| {
            assert(new_frame_indices.latest == prev_frame_indices.latest);
            assert(new_frame_indices.front != frame_index);
            prev_frame_indices = new_frame_indices;
        }

        return delta;
    }
};

// ffmpeg has a crappy untranslatable macro for this.
pub inline fn err2str(errnum: c_int) [c.AV_ERROR_MAX_STRING_SIZE:0]u8 {
    var buf: [c.AV_ERROR_MAX_STRING_SIZE:0]u8 = @splat(0);
    _ = c.av_make_error_string(&buf, buf.len, errnum);
    return buf;
}
