const builtin = @import("builtin");
const options = @import("options");
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const awebo = @import("../../../awebo.zig");
const proto = @import("../../../proto.zig");
const Core = @import("../../Core.zig");
const log = std.log.scoped(.@"video-stream");
const PacketBuffer = @import("../PacketBuffer.zig");
const video = @import("../video.zig");

pub const Frame = struct {
    width: u32,
    height: u32,
    image: video.Image,
};

pub const UiData = struct {
    data: ?*anyopaque,
    context: ?*anyopaque,
    deinit: *const fn (gpa: Allocator, context: ?*anyopaque, data: ?*anyopaque) void,
};

core: *Core,
format: proto.media.Format,
packet_buffer: PacketBuffer,
video_thread: Io.Future(void),

/// Convenience field that the UI can use to tie
/// related artifacts to a video stream, e.g. the
/// texture used to render the current frame.
ui_data: ?UiData,

decoder: Decoder,
last_keyframe_pts: usize = 0,

/// Triple buffering: with 3 frames, the frontend can use a frame while the decoder is decoding
/// into one, while the frontend can still get a new front frame at any time (without tearing).
frames: [3]Decoder.Frame,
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

const Decoder = switch (builtin.target.os.tag) {
    .macos => @import("MacOsDecoder.zig"),
    else => @import("FfmpegDecoder.zig"),
};

pub fn create(core: *Core, profile: enum { screen, camera }, format: proto.media.Format) !*video.Stream {
    const vs = try core.gpa.create(video.Stream);
    errdefer core.gpa.destroy(vs);

    vs.* = .{
        .core = core,
        .format = format,
        .packet_buffer = undefined,
        .video_thread = undefined,
        .ui_data = null,
        .decoder = undefined,
        .frames = undefined,
        .frame_indices = .init(.{ .front = .none, .latest = .none }),
    };

    vs.packet_buffer = .init(proto.media.Video.data_per_chunk, switch (profile) {
        .screen => .fromMilliseconds(1500),
        .camera => .fromMilliseconds(100),
    }, switch (profile) {
        .screen => 3_000_000,
        .camera => 1_000_000,
    });
    errdefer vs.packet_buffer.deinit(core.gpa);

    vs.decoder = try .init(vs.format.config, .fromProtoCodec(vs.format.codec));
    errdefer vs.decoder.deinit();

    var frame0: Decoder.Frame = try .create();
    errdefer frame0.destroy();
    var frame1: Decoder.Frame = try .create();
    errdefer frame1.destroy();
    var frame2: Decoder.Frame = try .create();
    errdefer frame2.destroy();
    vs.frames = .{ frame0, frame1, frame2 };

    vs.video_thread = try core.io.concurrent(videoThread, .{vs});
    errdefer vs.video_thread.cancel(core.io);

    return vs;
}

pub fn destroy(vs: *video.Stream, gpa: Allocator) void {
    // The video thread must exit before we can deinit decoder or packets.
    vs.video_thread.cancel(vs.core.io);
    for (&vs.frames) |*f| f.destroy();
    vs.decoder.deinit();
    vs.packet_buffer.deinit(gpa);
    if (vs.ui_data) |ui| ui.deinit(gpa, ui.context, ui.data);
    gpa.destroy(vs);
    log.debug("video stream destroyed", .{});
}

pub fn pushChunk(vs: *video.Stream, seq: u32, body: []u8) void {
    // const video_header: *align(1) proto.media.Video = @ptrCast(body.ptr);
    const video_header, const video_data = proto.media.Video.parse(body) orelse {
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

/// Called by the UI thread to update a texture with this frame.
pub fn getFrontFrame(vs: *video.Stream) ?Frame {
    // Set `front` to the most recently rendered frame.
    var prev = vs.frame_indices.load(.monotonic);
    while (prev.front != prev.latest) {
        prev = vs.frame_indices.cmpxchgWeak(prev, .{
            .front = prev.latest,
            .latest = prev.latest,
        }, .acq_rel, .monotonic) orelse .{
            .front = prev.latest,
            .latest = prev.latest,
        };
    }
    const frame: *Decoder.Frame = switch (prev.front) {
        .none => return null,
        _ => |i| &vs.frames[@backingInt(i)],
    };
    return .{
        .width = frame.width(),
        .height = frame.height(),
        .image = frame.image(),
    };
}

/// Runs as a high priority thread, pulls at regular intervals
/// from the packet buffer, decodes and schedules decoded frames
/// to the UI.
fn videoThread(vs: *video.Stream) void {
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
fn videoThreadFallible(vs: *video.Stream) !void {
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
                log.warn("lost packet, restarting from keyframe", .{});
                maybe_keyframe_pts = null;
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

        const delta_ms: u32 = vs.decodeFrame(packet.payload, packet.keyframe) catch |err| switch (err) {
            error.OutOfMemory,
            error.FatalFailure,
            => |e| return e,

            error.RetryableFailure,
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

        const frame_pts = keyframe_pts.addDuration(.fromMilliseconds(delta_ms));

        if (packet.keyframe) {
            maybe_keyframe_pts = frame_pts;
        }

        if (frame_pts.compare(.lt, Io.Clock.awake.now(io))) {
            // We haven't decoded this frame yet but it wanted to be presented before now!
            log.warn("skip through late frame", .{});
            continue;
        }

        try Io.Timeout.sleep(.{ .deadline = frame_pts.withClock(.awake) }, io);
    }
}
fn decodeFrame(vs: *video.Stream, framed_data: []const u8, keyframe: bool) !u32 {
    const delta: u32 = proto.media.read.int(u32, framed_data[0..@sizeOf(u32)]);
    const extradata_size = proto.media.read.int(u16, framed_data[@sizeOf(u32)..][0..@sizeOf(u16)]);
    const extradata = framed_data[@sizeOf(u32) + @sizeOf(u16) ..][0..extradata_size];
    const data = framed_data[@sizeOf(u32) + @sizeOf(u16) + extradata_size ..];

    if (!keyframe) {
        assert(extradata.len == 0);
    }

    // std.log.debug("keyframe: {} extradata_size: {}", .{ keyframe, extradata_size });
    // if (extradata_size > 0) std.log.debug("decoding frame - extradata: [{x}]", .{
    //     framed_data[@sizeOf(u32) + @sizeOf(u16) ..][0..extradata_size],
    // });

    var prev_frame_indices = vs.frame_indices.load(.acquire);
    const frame_index: FrameIndex = frame: {
        const front = @backingInt(prev_frame_indices.front);
        const latest = @backingInt(prev_frame_indices.latest);
        if (front != 0 and latest != 0) break :frame @fromBackingInt(0);
        if (front != 1 and latest != 1) break :frame @fromBackingInt(1);
        if (front != 2 and latest != 2) break :frame @fromBackingInt(2);
        unreachable; // i'm no mathematician but i don't think `{front,latest}` can be a superset of `{0,1,2}`
    };

    const pts = vs.last_keyframe_pts + delta;
    if (keyframe) vs.last_keyframe_pts = pts;

    try vs.decoder.decodeFrame(&vs.frames[@backingInt(frame_index)], pts, data, extradata);

    // Make the frame available by updating `frame_indices.latest`
    while (vs.frame_indices.cmpxchgWeak(prev_frame_indices, .{
        .front = prev_frame_indices.front,
        .latest = frame_index,
    }, .release, .monotonic)) |new_frame_indices| {
        assert(new_frame_indices.latest == prev_frame_indices.latest);
        assert(new_frame_indices.front != frame_index);
        prev_frame_indices = new_frame_indices;
    }

    return delta;
}
