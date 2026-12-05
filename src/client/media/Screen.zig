const ScreenCapture = @This();

const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const awebo = @import("../../awebo.zig");
const media = awebo.protocol.media;
const Core = @import("../Core.zig");
const PacketQueue = @import("PacketQueue.zig");
const ffmpeg = @import("ffmpeg.zig");
const VideoStream = @import("VideoStream.zig");
const MacOsInterface = @import("Screen/MacOS.zig").Interface;
const WaylandInterface = @import("Screen/Wayland.zig");

pub const State = union(enum) {
    off,
    active: Active,

    pub const Active = struct {
        config: media.Config,
        encoder: ffmpeg.Encoder,
    };
};

pub const Packet = struct {
    full_chunks: usize,
    last_chunk_data: usize,
    data: std.ArrayList(u8),
};

// This is where we might want to store state such as an array list of
// ScreenCapture sources in case that we can't rely on an OS-provided
// picker.
// windows: []Window
// displays: []Display

/// While capturing, this value is atomically replaced with a new frame by
/// the OS. Should be processed by the UI to show a preview of the current
/// stream, if desireable. The application can ignore this value, in which
/// case the OS is expected to clean it up but, if used, the client is
/// expected to:
/// 1. call swapFrame() to swap the value with null
/// 2. if it got a new frame, quickly copy pixel data out and call deinit.
new_frame: std.atomic.Value(?*Frame),
last_keyframe_ms: u64 = 0,
stop_mutex: Io.Mutex = .init,
sequence: u32 = 0,
packets: PacketQueue,
state: State = .off,
send: std.atomic.Value(bool) = .init(false),
os: OsInterface,

pub const OsInterface = switch (builtin.target.os.tag) {
    .macos => *MacOsInterface,
    .linux => WaylandInterface,
    else => *DummyInterface,
};

pub const supports_os_picker = switch (builtin.target.os.tag) {
    .macos => MacOsInterface.supports_os_picker,
    .linux => WaylandInterface.supports_os_picker,
    else => false,
};

pub const Frame = switch (builtin.target.os.tag) {
    .macos => MacOsInterface.MacOsFrame,
    .linux => WaylandInterface.WaylandFrame,
    else => DummyInterface.DummyFrame,
};

pub fn init(sc: *ScreenCapture, io: Io, gpa: Allocator) void {
    sc.* = .{ .packets = .empty, .new_frame = .init(null), .os = undefined };
    switch (builtin.target.os.tag) {
        .linux => sc.os.init(io, gpa, sc),
        .macos => MacOsInterface.init(&sc.os, gpa, sc),
        else => unreachable,
    }
    sc.packets.prepareBuffers(gpa, 200_000) catch |err| switch (err) {
        error.OutOfMemory => @panic("oom"),
    };
}

fn reset(sc: *ScreenCapture) void {
    sc.state = .off;
    sc.sequence = 0;
    sc.last_keyframe_ms = 0;
    sc.send.store(false, .unordered);
    sc.packets.reset();
}

pub fn deinit(sc: *ScreenCapture, gpa: Allocator) void {
    sc.os.deinit();
    sc.packets.deinit(gpa);
}

pub fn startCapture(
    sc: *ScreenCapture,
    lossless: bool,
    config: media.Config,
    display_idx: ?usize,
) !media.Format {
    assert(sc.state == .off);
    sc.reset();
    sc.state = .{
        .active = .{
            .config = config,
            .encoder = try .init(lossless, config, .screen),
        },
    };

    if (supports_os_picker) {
        sc.os.showOsPicker(config, sc.state.active.encoder.codec.pixFmtToImageKind());
    } else {
        sc.os.startCapture(config, display_idx.?);
    }

    return .{
        .config = config,
        .codec = sc.state.active.encoder.codec.kind,
    };
}

pub fn stopCapture(sc: *ScreenCapture) void {
    assert(sc.state == .active);

    sc.os.stopCapture();

    const core: *Core = @alignCast(@fieldParentPtr("screen_capture", sc));
    sc.stop_mutex.lockUncancelable(core.io);
    defer sc.stop_mutex.unlock(core.io);

    if (sc.frameSwap(null)) |frame| frame.release();
    sc.state.active.encoder.deinit();
    sc.state = .off;
}

// Called by the OS to signal that the stream was interruped externally.
pub fn streamWasInterrupted(sc: *ScreenCapture) callconv(.c) void {
    // todo
    _ = sc;
}

/// Called by the OS to provide a new frame.
pub fn framePush(sc: *ScreenCapture, frame: *Frame, delta_from_start_ms: u64) callconv(.c) void {
    const core: *Core = @alignCast(@fieldParentPtr("screen_capture", sc));
    if (!sc.stop_mutex.tryLock()) {
        frame.release();
        return;
    }
    defer sc.stop_mutex.unlock(core.io);
    blk: {
        const packet, const extradata = switch (sc.state.active.encoder.codec.pixFmtToImageKind()) {
            .videotoolbox => sc.state.active.encoder.encode(.{
                .videotoolbox = .{
                    .width = sc.state.active.config.width,
                    .height = sc.state.active.config.height,
                    .ptr = frame,
                },
            }, delta_from_start_ms) catch unreachable,
            else => sc.state.active.encoder.encode(frame.getImage(), delta_from_start_ms) catch unreachable,
        } orelse break :blk;
        const delta: u32 = @intCast(delta_from_start_ms - sc.last_keyframe_ms);
        const keyframe = extradata.len > 0;
        if (keyframe) sc.last_keyframe_ms = delta_from_start_ms;
        sc.compressedFramePush(packet, extradata, delta);
    }
    if (sc.frameSwap(frame)) |old| {
        std.log.debug("gui thread dropped a frame!", .{});
        old.release();
    }
}

/// Called by UI to pull a new frame to show as a preview.
pub fn framePull(sc: *ScreenCapture) ?*Frame {
    return sc.frameSwap(null);
}

fn frameSwap(sc: *ScreenCapture, new: ?*Frame) ?*Frame {
    return sc.new_frame.swap(new, .acq_rel);
}

pub fn compressedFramePush(
    sc: *ScreenCapture,
    data: []const u8,
    extradata: []const u8,
    delta: u32,
) void {
    if (!sc.send.load(.unordered)) return;

    const core: *Core = @alignCast(@fieldParentPtr("screen_capture", sc));
    pushPacket(core, &sc.sequence, &sc.packets, .screen, data, extradata, delta);
}

pub fn pushPacket(
    core: *Core,
    sequence: *u32,
    packets: *PacketQueue,
    kind: awebo.protocol.media.StreamKind,
    data: []const u8,
    extradata: []const u8,
    delta: u32,
) void {
    const gpa = core.gpa;

    const header_size = @sizeOf(media.Header);
    const video_size = @sizeOf(media.Video);
    const framing_size: u16 = header_size + video_size;
    const delta_size = @sizeOf(@TypeOf(delta));
    const extradata_size_size = @sizeOf(u16);
    const full_chunk_data = 1280 - framing_size;
    const total_size = delta_size + extradata_size_size + extradata.len + data.len;
    const last_chunk_data: u16 = switch (total_size % full_chunk_data) {
        0 => full_chunk_data,
        else => |n| @intCast(n),
    };
    const total_chunks = std.math.divCeil(usize, total_size, full_chunk_data) catch unreachable;
    const keyframe = extradata.len > 0;

    {
        const packet_buf = (packets.beginWrite(gpa, .{
            .num_chunks = @intCast(total_chunks),
            .last_chunk_len = framing_size + last_chunk_data,
        }) catch |err| switch (err) {
            error.OutOfMemory => @panic("oom"),
        }) orelse {
            std.log.debug("dropping screencapture frame, network thread is too slow!", .{});
            return;
        };
        defer packets.commitWrite();

        sequence.* += 1;

        // std.log.debug("packet {} total size {} framed size {} extradata: [{x}]", .{
        //     sequence.*,
        //     total_size,
        //     (total_chunks * framing_size) + total_size,
        //     extradata,
        // });

        const header: media.Header = .{
            .stream_id = .{ .client_id = .{ .slot = 0, .user_id = .invalid }, .kind = kind },
            .sequence = sequence.*,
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
                media.write.int(u16, chunk[offset_in_chunk..][0..extradata_size_size], @intCast(extradata.len));
                offset_in_chunk += extradata_size_size;
                @memcpy(chunk[offset_in_chunk..][0..extradata.len], extradata);
                offset_in_chunk += @intCast(extradata.len);
            }
            const chunk_data_len = chunk.len - offset_in_chunk;
            @memcpy(chunk[offset_in_chunk..], data[offset..][0..chunk_data_len]);
            offset += chunk_data_len;
        }
        assert(offset == data.len);
    }

    core.outgoing_media_packet_ready.set(core.io);
}

pub const DummyInterface = opaque {
    pub fn init(sc: *ScreenCapture) *DummyInterface {
        _ = sc;
        return undefined;
    }

    pub fn deinit(di: *DummyInterface) void {
        _ = di;
    }

    pub fn showOsPicker(di: *DummyInterface, config: media.Config, kind: VideoStream.ImageKind) void {
        _ = di;
        _ = config;
        _ = kind;
    }

    pub fn stopCapture(di: *DummyInterface) void {
        _ = di;
    }

    pub const DummyFrame = struct {
        pub fn release(f: *DummyFrame) void {
            _ = f;
        }

        pub fn getImage(f: *DummyFrame) VideoStream.Image {
            _ = f;
            return undefined;
        }
    };
};
