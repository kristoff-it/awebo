const VideoCapture = @This();

kind: Kind,
core: *Core,

packets: PacketQueue,
frame_indices: std.atomic.Value(FrameIndices),
frames: [3]video.Image,

active: ?struct {
    client_id: proto.client.Id,
    format: proto.media.Format,
    encoder: Encoder,
    last_keyframe_ms: ?u64,
    sequence: u32,
},

const Encoder = switch (builtin.target.os.tag) {
    .macos => @import("Capture/MacosEncoder.zig"),
    else => @import("Capture/FfmpegEncoder.zig"),
};

pub const EncoderConfig = struct {
    codec: proto.media.Format.Codec,
    extradata: []const u8,
};

pub const Kind = enum {
    camera,
    screen,
    fn streamKind(k: Kind) proto.media.StreamKind {
        return switch (k) {
            .camera => .camera,
            .screen => .screen,
        };
    }
};

pub fn init(kind: Kind, core: *Core) VideoCapture {
    return .{
        .kind = kind,
        .core = core,
        .packets = .empty,
        .frame_indices = .init(.{ .latest = .none, .front = .none }),
        .frames = undefined,
        .active = null,
    };
}
pub fn deinit(vc: *VideoCapture, gpa: Allocator) void {
    assert(vc.active == null);
    vc.packets.deinit(gpa);
}

pub fn start(vc: *VideoCapture, config: proto.media.Config) error{
    OutOfMemory,
    EncoderInitFail,
}!EncoderConfig {
    assert(vc.active == null);
    const client_id: proto.client.Id = client_id: {
        const host_id = vc.core.active_call.connected.host_id;
        const host = vc.core.getHost(host_id).?;
        break :client_id .{
            .user_id = host.self_user_id,
            .slot = host.connection.active.client_slot,
        };
    };
    vc.active = .{
        .client_id = client_id,
        .format = undefined,
        .encoder = undefined,
        .last_keyframe_ms = 0,
        .sequence = 0,
    };
    errdefer vc.active = null;

    const encoder_config = try vc.active.?.encoder.init(vc, config, .{ .yuv = .bt709f });
    vc.active.?.format = .{ .config = config, .codec = encoder_config.codec };
    return encoder_config;
}
pub fn stop(vc: *VideoCapture) void {
    defer vc.active = null;
    const active = &vc.active.?;
    active.encoder.deinit();
}

pub const FrameIndex = enum(u2) { none = 3, _ };

const FrameIndices = packed struct(u32) {
    latest: FrameIndex,
    front: FrameIndex,
    _: u28 = 0,
};

/// Called by UI to pull a new frame to show as a preview.
pub fn acquireFrontFrame(vc: *VideoCapture) ?video.Image {
    // Set `front` to the most recently rendered frame.
    var prev = vc.frame_indices.load(.monotonic);
    while (prev.front != prev.latest) {
        prev = vc.frame_indices.cmpxchgWeak(prev, .{
            .front = prev.latest,
            .latest = prev.latest,
        }, .acquire, .monotonic) orelse .{
            .front = prev.latest,
            .latest = prev.latest,
        };
    }
    return switch (prev.front) {
        .none => null,
        _ => |i| vc.frames[@backingInt(i)],
    };
}
pub fn releaseFrontFrame(vc: *VideoCapture, io: Io) void {
    const prev = vc.frame_indices.fetchOr(.{
        .front = .none,
        .latest = @fromBackingInt(0),
    }, .release);
    assert(prev.front != .none);
    if (prev.latest == .none) {
        // Capture is stopping, and the capture thread was waiting for the front frame to be
        // released before freeing the frames, so we need to signal it.
        io.futexWake(FrameIndices, &vc.frame_indices.raw, 1);
    }
}

/// Called when the video capture is terminating, before the frames are destroyed; blocks until any
/// other active threads are no longer using any frame memory.
pub fn waitToFreeFrames(vc: *VideoCapture, io: Io) void {
    var prev = vc.frame_indices.fetchOr(.{
        .front = @fromBackingInt(0),
        .latest = .none,
    }, .acquire);
    while (prev.front != .none) {
        // GUI thread is still reading something; wait until it finishes.
        io.futexWaitUncancelable(FrameIndices, &vc.frame_indices.raw, prev);
        prev = vc.frame_indices.load(.acquire);
        std.log.debug("waiting for GUI to release front frame before stopping", .{});
    }
}

/// Never returns `.none`.
pub fn writableFrame(vc: *VideoCapture) FrameIndex {
    const prev = vc.frame_indices.load(.acquire);
    const front = @backingInt(prev.front);
    const latest = @backingInt(prev.latest);
    if (front != 0 and latest != 0) return @fromBackingInt(0);
    if (front != 1 and latest != 1) return @fromBackingInt(1);
    if (front != 2 and latest != 2) return @fromBackingInt(2);
    unreachable; // i'm no mathematician but i don't think `{front,latest}` can be a superset of `{0,1,2}`
}

pub fn newFrame(vc: *VideoCapture, new_index: FrameIndex) void {
    var prev = vc.frame_indices.load(.monotonic);
    while (true) {
        assert(prev.latest != new_index);
        assert(prev.front != new_index);
        prev = vc.frame_indices.cmpxchgWeak(prev, .{
            .front = prev.front,
            .latest = new_index,
        }, .release, .monotonic) orelse break;
    }
}

/// Must be called from the same thread which is calling `newFrame`. Usually, `newFrame` and
/// `encodeFrame` are called alternately; however, if the video does not change for a frame, the
/// same image may be reused by eliding the `newFrame` call.
pub fn encodeFrame(vc: *VideoCapture, pts_ms: u64) void {
    const frame_index = vc.frame_indices.load(.monotonic).latest;
    if (frame_index == .none) return;
    vc.active.?.encoder.encode(
        vc,
        vc.frames[@backingInt(frame_index)],
        pts_ms,
    ) catch |err| switch (err) {
        error.AlreadyReported => return,
    };
}

/// Called by the encoder.
pub fn processEncodedFrame(
    vc: *VideoCapture,
    frame_data: []const u8,
    keyframe: bool,
    pts_ms: u64,
) void {
    const media = proto.media;

    const core = vc.core;
    const gpa = core.gpa;

    const delta: u32 = delta: {
        const keyframe_pts_ms = vc.active.?.last_keyframe_ms orelse break :delta 0;
        break :delta @intCast(pts_ms - keyframe_pts_ms);
    };
    if (keyframe) {
        vc.active.?.last_keyframe_ms = pts_ms;
    }

    const header_size = @sizeOf(media.Header);
    const video_size = @sizeOf(media.Video);
    const framing_size: u16 = header_size + video_size;
    const delta_size = @sizeOf(@TypeOf(delta));
    const full_chunk_data = 1280 - framing_size;
    const total_size = delta_size + frame_data.len;
    const last_chunk_data: u16 = switch (total_size % full_chunk_data) {
        0 => full_chunk_data,
        else => |n| @intCast(n),
    };
    const total_chunks = std.math.divCeil(usize, total_size, full_chunk_data) catch unreachable;

    {
        const packet_buf = (vc.packets.beginWrite(gpa, .{
            .num_chunks = @intCast(total_chunks),
            .last_chunk_len = framing_size + last_chunk_data,
        }) catch |err| switch (err) {
            error.OutOfMemory => @panic("oom"),
        }) orelse {
            std.log.debug("dropping screencapture frame, network thread is too slow!", .{});
            return;
        };
        defer vc.packets.commitWrite();

        vc.active.?.sequence += 1;

        // std.log.debug("packet {} total size {} framed size {}", .{
        //     vc.active.?.sequence,
        //     total_size,
        //     (total_chunks * framing_size) + total_size,
        // });

        const header: media.Header = .{
            .stream_id = .{
                .client_id = vc.active.?.client_id,
                .kind = vc.kind.streamKind(),
            },
            .sequence = vc.active.?.sequence,
        };

        var offset: usize = 0;
        for (0..total_chunks) |chunk_index| {
            const chunk_overlong = packet_buf[chunk_index * 1280 ..];
            const chunk = chunk_overlong[0..@min(chunk_overlong.len, 1280)];
            media.write.packedStruct(media.Header, chunk[0..header_size], header);
            media.write.packedStruct(media.Video, chunk[header_size..][0..video_size], .{
                .chunk_id = @intCast(chunk_index),
                .total_chunks = @intCast(total_chunks),
                .keyframe = keyframe,
            });
            var offset_in_chunk: u16 = framing_size;
            if (chunk_index == 0) {
                media.write.int(u32, chunk[offset_in_chunk..][0..delta_size], delta);
                offset_in_chunk += delta_size;
            }
            const chunk_data_len = chunk.len - offset_in_chunk;
            @memcpy(chunk[offset_in_chunk..], frame_data[offset..][0..chunk_data_len]);
            offset += chunk_data_len;
        }
        assert(offset == frame_data.len);
    }

    core.outgoing_media_packet_ready.set(core.io);
}

const proto = @import("../../../proto.zig");
const video = @import("../video.zig");
const Core = @import("../../Core.zig");
const PacketQueue = @import("../PacketQueue.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;

const builtin = @import("builtin");
