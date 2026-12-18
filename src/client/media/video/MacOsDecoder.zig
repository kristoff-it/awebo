const Decoder = @This();

const c = @import("c");
const std = @import("std");
const proto = @import("../../../proto.zig");
const video = @import("../video.zig");
const log = std.log.scoped(.@"macos-decoder");

manager: *Manager,

pub fn init(_: proto.media.Config, codec: video.Codec) error{OutOfMemory}!Decoder {
    if (codec != .h264) @panic("TODO: support codecs other than h264 in macos decoder");

    return .{
        .manager = Manager.decoderManagerInit() orelse {
            return error.OutOfMemory;
        },
    };
}

pub fn deinit(d: *Decoder) void {
    d.manager.deinit();
}

pub fn reset(d: *Decoder) void {
    d.manager.reset();
}

pub fn decodeFrame(d: *Decoder, frame: *Frame, pts: usize, data: []const u8, extradata: []const u8) error{ OutOfMemory, RetryableFailure, FatalFailure }!void {
    const extra: ?[*]const [*]const u8, const sizes: ?[*]const usize = blk: {
        if (extradata.len == 0) break :blk .{ null, null };

        var extra: [2][*]const u8 = undefined;
        var sizes: [2]usize = undefined;

        var offset: usize = 0;
        log.debug("extradata len = {}", .{extradata.len});
        for (&extra, &sizes) |*e, *s| {
            s.* = @intCast(std.mem.readInt(u32, extradata[offset..][0..4], .little));
            log.debug("s = {}", .{s.*});
            offset += 4;
            e.* = extradata[offset..].ptr;
        }

        break :blk .{ &extra, &sizes };
    };

    const ok = d.manager.decodeFrame(pts, data.ptr, data.len, 2, extra, sizes, &frame.ptr);
    if (!ok) return error.RetryableFailure;
}

pub const Frame = struct {
    ptr: c.CVImageBufferRef = null,

    pub fn create() error{OutOfMemory}!Frame {
        return .{};
    }

    pub fn destroy(f: *Frame) void {
        c.CVPixelBufferRelease(f.ptr);
    }

    pub fn width(f: Frame) u32 {
        return @intCast(c.CVPixelBufferGetWidth(f.ptr));
    }

    pub fn height(f: Frame) u32 {
        return @intCast(c.CVPixelBufferGetHeight(f.ptr));
    }

    pub fn image(f: Frame) video.Image {
        const pixels: *video.CoreVideoPixelBuffer = @ptrCast(f.ptr);
        return .{ .in_memory = pixels.toMemory() };
    }
};

const Manager = opaque {
    extern fn decoderManagerInit() ?*Manager;
    const init = decoderManagerInit;

    extern fn decoderManagerDeinit(*Manager) void;
    const deinit = decoderManagerDeinit;

    extern fn decoderManagerReset(*Manager) void;
    const reset = decoderManagerReset;

    extern fn decoderManagerFrame(*Manager, usize, [*]const u8, usize, usize, ?[*]const [*]const u8, ?[*]const usize, *c.CVImageBufferRef) bool;
    const decodeFrame = decoderManagerFrame;
};
