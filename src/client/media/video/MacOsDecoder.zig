const Decoder = @This();

const c = @import("c");
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proto = @import("../../../proto.zig");
const video = @import("../video.zig");
const log = std.log.scoped(.@"macos-decoder");

const NalFormat = enum { avcc, annex_b };

manager: *Manager,
nal_format: NalFormat,
/// Buffer for converting the frame NAL format to AVCC if necessary; see `decodeFrame`.
frame_convert_buf: []u8,

pub fn init(
    gpa: Allocator,
    config: proto.media.Config,
    codec: video.Codec,
    extradata: []const u8,
) error{ OutOfMemory, DecoderInitFail }!Decoder {
    if (codec != .h264) {
        log.err("TODO: support codecs other than h264 in macos decoder", .{});
        return error.DecoderInitFail;
    }

    // VideoToolbox only supports H.264 streams in the AVCC format, so it's our job to inspect
    // `extradata` and figure out if it looks like Annex-B or AVCC extradata. If it's Annex-B, we'll
    // need to convert extradata now, *and* convert each frame as we receive them. Fun!

    const nal_format: NalFormat = f: {
        // Just to be annoying, Annex-B bitstreams have two possible start codes, and both are seen
        // in practice (even both within the same stream!). I'm not entirely sure if it's possible
        // for extradata to use the 3-byte format (that might be limited to actual frames), but
        // let's allow it to be safe.
        if (std.mem.startsWith(u8, extradata, &.{ 0x00, 0x00, 0x00, 0x01 }) or
            std.mem.startsWith(u8, extradata, &.{ 0x00, 0x00, 0x01 }))
        {
            break :f .annex_b;
        }
        if (std.mem.startsWith(u8, extradata, &.{0x01})) {
            break :f .avcc;
        }
        // Uhh, a secret third format? Let's just guess AVCC and (presumably) let decoding fail.
        log.warn("unrecognized NAL format in extradata", .{});
        break :f .avcc;
    };

    var avcc_aw: Io.Writer.Allocating = .init(gpa);
    defer avcc_aw.deinit();

    const avcc_extradata: []const u8 = switch (nal_format) {
        .avcc => extradata,
        .annex_b => avcc_extradata: {
            annexBExtradataToAvcc(extradata, &avcc_aw.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                error.InvalidExtradata => {
                    break :avcc_extradata extradata; // Just let the decoder fail.
                },
            };
            // No `flush` needed for an `Io.Writer.Allocating`.
            break :avcc_extradata avcc_aw.written();
        },
    };

    const manager: *Manager = Manager.init(
        config.width,
        config.height,
        avcc_extradata.ptr,
        avcc_extradata.len,
    ) orelse {
        return error.DecoderInitFail;
    };
    errdefer manager.deinit();

    return .{
        .manager = manager,
        .nal_format = nal_format,
        .frame_convert_buf = &.{},
    };
}

pub fn deinit(d: *Decoder, gpa: Allocator) void {
    gpa.free(d.frame_convert_buf);
    d.manager.deinit();
}

pub fn reset(d: *Decoder) void {
    d.manager.reset();
}

pub fn decodeFrame(
    d: *Decoder,
    frame: *Frame,
    orig_data: []const u8,
    force_color_repr: ?video.ColorRepr,
    gpa: Allocator,
) error{ OutOfMemory, RetryableFailure }!void {
    if (force_color_repr != null) {
        @panic("force_color_repr unsupported in macOS decoder");
    }

    const avcc_data: []const u8 = switch (d.nal_format) {
        .avcc => orig_data,
        .annex_b => avcc: {
            // Convert the Annex-B packet to AVCC format.
            var aw: Io.Writer.Allocating = .initOwnedSlice(gpa, d.frame_convert_buf);
            defer d.frame_convert_buf = aw.toArrayList().allocatedSlice();
            // This is a good estimate of how much memory we'll need.
            try aw.ensureUnusedCapacity(orig_data.len);
            // Write each NAL prefixed with a 4-byte length. (4 bytes was what we specified in our
            // converted `extradata`, see `annexBExtradataToAvcc`.)
            var it: AnnexBNalIterator = .init(orig_data);
            while (it.next()) |nal| {
                const nal_len = std.math.cast(u32, nal.len) orelse {
                    break :avcc orig_data; // Just let the decoder fail.
                };
                aw.writer.writeInt(u32, nal_len, .big) catch |err| switch (err) {
                    error.WriteFailed => return error.OutOfMemory,
                };
                aw.writer.writeAll(nal) catch |err| switch (err) {
                    error.WriteFailed => return error.OutOfMemory,
                };
            }
            // No `flush` needed for an `Io.Writer.Allocating`.
            break :avcc aw.written();
        },
    };
    if (d.manager.frame(avcc_data.ptr, avcc_data.len)) |new_pix_buf| {
        if (frame.pixel_buffer) |old_pix_buf| old_pix_buf.release();
        frame.pixel_buffer = new_pix_buf;
    } else {
        return error.RetryableFailure;
    }
}

pub const Frame = struct {
    pixel_buffer: ?*video.CoreVideoPixelBuffer,

    pub fn create() error{OutOfMemory}!Frame {
        return .{ .pixel_buffer = null };
    }

    pub fn destroy(f: *Frame) void {
        if (f.pixel_buffer) |pb| pb.release();
        f.* = undefined;
    }

    pub fn width(f: Frame) u32 {
        return f.pixel_buffer.?.getWidth();
    }

    pub fn height(f: Frame) u32 {
        return f.pixel_buffer.?.getHeight();
    }

    pub fn image(f: Frame) video.Image {
        return .{ .videotoolbox = f.pixel_buffer.? };
    }
};

const Manager = opaque {
    extern fn decoderManagerInit(u32, u32, [*]const u8, usize) ?*Manager;
    const init = decoderManagerInit;

    extern fn decoderManagerDeinit(*Manager) void;
    const deinit = decoderManagerDeinit;

    extern fn decoderManagerReset(*Manager) void;
    const reset = decoderManagerReset;

    extern fn decoderManagerFrame(*Manager, [*]const u8, usize) ?*video.CoreVideoPixelBuffer;
    const frame = decoderManagerFrame;
};

fn annexBExtradataToAvcc(
    extradata: []const u8,
    w: *Io.Writer,
) (Io.Writer.Error || error{InvalidExtradata})!void {
    // This implementation is partially based on this blog post:
    // https://aviadr1.blogspot.com/2010/05/h264-extradata-partially-explained-for.html

    // First we just need to know how many NALs there even are:
    const nal_count: usize = nal_count: {
        var n: usize = 0;
        var it: AnnexBNalIterator = .init(extradata);
        while (it.next()) |_| n += 1;
        break :nal_count n;
    };

    // Now start actually writing out the NALs in the AVCC format. The first NAL in the extradata
    // slice is the single SPS NAL, all others are PPS NALs.
    var it: AnnexBNalIterator = .init(extradata);
    const sps = it.next() orelse return error.InvalidExtradata;

    try w.writeAll(&.{
        0x1,
        sps[1],
        sps[2],
        sps[3],
        // The 3 below means that NALs in the main bitstream will be prefixed with 4-byte lengths
        // (we will convert to this format in `decodeFrame`). This does not affect the extradata
        // encoding, which always uses 2-byte lengths for the SPS and PPS NALs.
        0xFC | 3,
        0xE0 | 1,
    });
    const sps_len = std.math.cast(u16, sps.len) orelse return error.InvalidExtradata;
    try w.writeInt(u16, sps_len, .big);
    try w.writeAll(sps);

    // The number of PPS NALs is the total number of NALs minus the single SPS NAL we just handled.
    const pps_nal_count = std.math.cast(u8, nal_count - 1) orelse return error.InvalidExtradata;
    try w.writeByte(pps_nal_count);
    for (0..pps_nal_count) |_| {
        const pps = it.next().?;
        const pps_len = std.math.cast(u16, pps.len) orelse return error.InvalidExtradata;
        try w.writeInt(u16, pps_len, .big);
        try w.writeAll(pps);
    }
    assert(it.next() == null);
}

const AnnexBNalIterator = struct {
    /// Always begins with a 3-byte NAL start code (00 00 01), unless all NALs have been consumed.
    remaining: []const u8,
    fn init(slice: []const u8) AnnexBNalIterator {
        if (std.mem.startsWith(u8, slice, &.{ 0x00, 0x00, 0x00, 0x01 })) {
            return .{ .remaining = slice[1..] };
        } else if (std.mem.startsWith(u8, slice, &.{ 0x00, 0x00, 0x01 })) {
            return .{ .remaining = slice };
        } else if (slice.len == 0) {
            return .{ .remaining = slice };
        } else {
            log.err("invalid H.264 Annex-B bitstream", .{});
            return .{ .remaining = &.{} };
        }
    }
    fn next(it: *AnnexBNalIterator) ?[]const u8 {
        if (it.remaining.len == 0) return null;
        const nal_overlong = std.mem.cutPrefix(u8, it.remaining, &.{ 0x00, 0x00, 0x01 }).?;
        // NALs are prefixed by a start code of either 3 bytes (00 00 01) or 4 bytes (00 00 00 01).
        // Since the 3-byte code is a suffix of the 4-byte code, scan for the 3-byte code, then check if it's actually the 4-byte one.
        if (std.mem.find(u8, nal_overlong, &.{ 0x00, 0x00, 0x01 })) |next_code_start| {
            it.remaining = nal_overlong[next_code_start..];
            if (std.mem.endsWith(u8, nal_overlong[0..next_code_start], &.{0x00})) {
                // This is actually a 4-byte code, the NAL is one byte shorter.
                return nal_overlong[0 .. next_code_start - 1];
            } else {
                return nal_overlong[0..next_code_start];
            }
        } else {
            // No more start codes, this is the last NAL.
            const nal = nal_overlong;
            it.remaining = nal[nal.len..];
            return nal;
        }
    }
};
