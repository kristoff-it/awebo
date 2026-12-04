const VideoStream = @This();

const builtin = @import("builtin");
const options = @import("options");
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const awebo = @import("../../awebo.zig");
const media = awebo.protocol.media;
const Core = @import("../Core.zig");
const log = std.log.scoped(.@"video-stream");
const ffmpeg = @import("ffmpeg.zig");
const PacketBuffer = @import("PacketBuffer.zig");

// Must be kept in sync with OS definitions:
// - macos/video.h
pub const ImageKind = enum(u8) {
    yuv = 0,
    nv12 = 1,
    videotoolbox = 2, // macos
    bgra = 3,
    vaapi = 4, // linux
};

pub const Image = union(ImageKind) {
    yuv: Yuv,
    nv12: Nv12,
    videotoolbox: struct {
        width: u32,
        height: u32,
        ptr: *anyopaque,
    },
    bgra: BGRx,
    vaapi: struct {
        width: u32,
        height: u32,
        ptr: *anyopaque,
    },

    pub const BGRx = struct {
        width: u32,
        height: u32,
        pixels: [*]u8,
        stride: u32,
    };

    pub const YuvColor = enum(u8) { bt601v, bt601f, bt709v, bt709f, bt2020v, bt2020f };
    pub const Yuv = extern struct {
        width: u32,
        height: u32,
        y: [*]u8,
        y_stride: u32,
        cb: [*]u8,
        cb_stride: u32,
        cr: [*]u8,
        cr_stride: u32,
        color: YuvColor,
    };
    pub const Nv12 = extern struct {
        width: u32,
        height: u32,
        y: [*]u8,
        y_stride: u32,
        cbcr: [*]u8,
        cbcr_stride: u32,
        color: YuvColor,
    };
};

pub const UiData = struct {
    data: ?*anyopaque,
    context: ?*anyopaque,
    deinit: *const fn (gpa: Allocator, context: ?*anyopaque, data: ?*anyopaque) void,
};

core: *Core,
format: awebo.protocol.media.Format,
packet_buffer: PacketBuffer,
video_thread: Io.Future(void),

frame_back: std.atomic.Value(?*Decoder.Frame) = .init(null),
frame_front: std.atomic.Value(?*Decoder.Frame) = .init(null),

/// Convenience field that the UI can use to tie
/// related artifacts to a video stream, e.g. the
/// texture used to render the current frame.
ui_data: ?UiData,

decoder: Decoder,

const Decoder = if (options.dummy) Dummy else ffmpeg.Decoder;

pub fn create(core: *Core, profile: enum { screen, camera }, format: awebo.protocol.media.Format) !*VideoStream {
    const vs = try core.gpa.create(VideoStream);
    errdefer core.gpa.destroy(vs);

    vs.* = .{
        .core = core,
        .format = format,
        .packet_buffer = undefined,
        .video_thread = undefined,
        .frame_back = .init(null),
        .frame_front = .init(null),
        .ui_data = null,
        .decoder = undefined,
    };

    vs.packet_buffer = .init(awebo.protocol.media.Video.data_per_chunk, switch (profile) {
        .screen => .fromMilliseconds(500),
        .camera => .fromMilliseconds(100),
    });
    errdefer vs.packet_buffer.deinit(core.gpa);

    vs.decoder = try .init(vs);
    errdefer vs.decoder.deinit();

    vs.video_thread = try core.io.concurrent(videoThread, .{vs});
    errdefer vs.video_thread.cancel(core.io);

    return vs;
}

pub fn destroy(vs: *VideoStream, gpa: Allocator) void {
    // The video thread must exit before we can deinit decoder or packets.
    vs.video_thread.cancel(vs.core.io);
    vs.decoder.deinit();
    vs.packet_buffer.deinit(gpa);
    if (vs.swapBackFrame(null)) |frame| frame.release();
    if (vs.swapFrontFrame(null)) |frame| frame.release();
    if (vs.ui_data) |ui| ui.deinit(gpa, ui.context, ui.data);
    gpa.destroy(vs);
    log.debug("video stream destroyed", .{});
}

pub fn pushChunk(vs: *VideoStream, seq: u32, body: []u8) void {
    // const video_header: *align(1) awebo.protocol.media.Video = @ptrCast(body.ptr);
    const video_header, const video_data = media.Video.parse(body) orelse {
        log.debug("discarding malformed packet", .{});
        return;
    };
    vs.packet_buffer.receiveChunk(vs.core.io, vs.core.gpa, .{
        .seq = seq,
        .keyframe = video_header.keyframe,
        .chunks_len = video_header.total_chunks,
        .chunk_index = video_header.chunk_id,
        .payload = video_data,
    }) catch |err| switch (err) {
        error.OutOfMemory => std.process.fatal("oom", .{}),
        error.Canceled => {},
        error.AlreadyReported => {},
    };
}

/// Function with C callconv that the OS can invoke whenever
/// a new video frame is ready.
pub fn swapBackFrame(vs: *VideoStream, new: ?*Decoder.Frame) callconv(.c) ?*Decoder.Frame {
    return vs.frame_back.swap(new, .acq_rel);
}

/// Called by the UI thread to update a texture with this frame.
pub fn swapFrontFrame(vs: *VideoStream, new: ?*Decoder.Frame) ?*Decoder.Frame {
    return vs.frame_front.swap(new, .acq_rel);
}

/// Runs as a high priority thread, pulls at regular intervals
/// from the packet buffer, decodes and schedules decoded frames
/// to the UI.
fn videoThread(vs: *VideoStream) void {
    log.debug("video thread started", .{});
    videoThreadFallible(vs) catch |err| switch (err) {
        error.Canceled => {
            // clean exit
            log.debug("video thread exited cleanly", .{});
        },
        else => {
            log.err("video thread exited with error {t}", .{err});
            if (@errorReturnTrace()) |et| std.debug.dumpErrorReturnTrace(et);
        },
    };
}
fn videoThreadFallible(vs: *VideoStream) !void {
    awebo.network_utils.setCurrentThreadRealtime(33);

    const io = vs.core.io;
    var maybe_keyframe_pts: ?Io.Timestamp = null;
    var last_seq: u32 = 0;
    while (true) {
        const packet: PacketBuffer.SubmittedPacket = if (maybe_keyframe_pts == null) packet: {
            const packet = try vs.packet_buffer.restartFromKeyframe(io);
            assert(packet.keyframe);
            break :packet packet;
        } else vs.packet_buffer.nextPacket(io) catch |err| switch (err) {
            else => |e| return e,
            error.NoPacket => {
                log.warn("lost packet, future decode may fail", .{});
                last_seq = try vs.packet_buffer.skipOne(io);
                continue;
            },
        };

        if (maybe_keyframe_pts) |*keyframe_pts| {
            keyframe_pts.* = keyframe_pts.addDuration(packet.correction);
        }

        if (!packet.keyframe and packet.seq != last_seq + 1) {
            log.warn("sequence jumped {d} -> {d}, future decode may fail", .{ last_seq, packet.seq });
        }
        last_seq = packet.seq;

        if (maybe_keyframe_pts == null and !packet.keyframe) {
            // We missed one or more packets so are now waiting for a keyframe before resuming
            // presentation. This is not a keyframe, so it's useless to us.
            log.debug("skipping non-keyframe", .{});
            continue;
        }

        if (packet.partial) {
            log.warn("decoding partial packet with seq {d}", .{packet.seq});
        }

        _ = vs.decoder.decodeFrame(packet.payload, packet.keyframe) catch |err| switch (err) {
            error.OutOfMemory,
            error.NoSuitableCodec,
            => |e| return e,

            error.SendPacketFailed,
            error.ReceiveFrameFailed,
            error.NeedMoreData,
            error.EndOfStream,
            => |e| {
                if (packet.partial) {
                    log.warn("failed to decode partial packet: {t}", .{e});
                } else {
                    log.err("failed to decode complete packet: {t}", .{e});
                }
                // The decoder is in an invalid state, so we need to reinitialize it and
                // continue from the next keyframe.
                vs.decoder.reset();
                maybe_keyframe_pts = null;
                continue;
            },
        };

        const keyframe_pts = maybe_keyframe_pts orelse {
            assert(packet.keyframe);
            // We've decoded this keyframe so that we can start presenting frames again, but for
            // simplicity (and to err on the side of less latency) we don't present the keyframe
            // itself.
            maybe_keyframe_pts = Io.Clock.awake.now(io);
            continue;
        };

        const delta: u32 = media.read.int(u32, packet.payload[0..@sizeOf(u32)]);
        const frame_pts = keyframe_pts.addDuration(.fromMilliseconds(delta));

        if (packet.keyframe) {
            maybe_keyframe_pts = frame_pts;
        }

        if (frame_pts.compare(.lt, Io.Clock.awake.now(io))) {
            // We haven't decoded this frame yet but it wanted to be presented before now!
            log.warn("skip through late frame", .{});
            continue;
        }

        try Io.Timeout.sleep(.{ .deadline = frame_pts.withClock(.awake) }, io);

        const front = vs.swapFrontFrame(vs.swapBackFrame(null));
        if (front) |f| {
            log.warn("UI did not consume front frame!", .{});
            f.release();
        }
    }
}

const Dummy = struct {
    pub const Frame = opaque {
        pub fn release(f: *Frame) void {
            _ = f;
        }

        pub fn getImage(f: *Frame) Image {
            _ = f;
            return .{
                .bgra = .{
                    .height = 0,
                    .width = 0,
                    .pixels = &.{},
                },
            };
        }
    };

    pub fn init(vs: *VideoStream) error{OutOfMemory}!Dummy {
        _ = vs;
        return .{};
    }
    pub fn start(d: *Dummy, data: []const u8) !void {
        _ = d;
        _ = data;
    }
    pub fn release(d: *Dummy) void {
        _ = d;
    }
    pub fn decodeFrame(d: *Dummy, data: []const u8, keyframe: bool) !u32 {
        _ = d;
        _ = data;
        _ = keyframe;
        return 0;
    }
};
