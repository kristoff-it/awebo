pub const Capture = @import("video/Capture.zig");
pub const Stream = @import("video/Stream.zig");
pub const Decoder = switch (builtin.target.os.tag) {
    .macos => @import("video/MacOsDecoder.zig"),
    else => @import("video/FfmpegDecoder.zig"),
};
pub const FfmpegScaler = @import("video/FfmpegScaler.zig");

pub const ColorRepr = union(enum) {
    rgb: Rgb,
    yuv: Yuv,
    pub const Rgb = enum {
        /// Non-linear sRGB (BT.709 primaries, IEC 61966-2-1 transfer function)
        srgb,
    };
    pub const Yuv = enum {
        bt601v,
        bt601f,
        bt709v,
        bt709f,
        bt2020v,
        bt2020f,
    };
};

pub const Image = union(enum) {
    videotoolbox: switch (builtin.target.os.tag) {
        .macos => *CoreVideoPixelBuffer,
        else => noreturn,
    },
    vaapi: switch (builtin.target.os.tag) {
        .linux => *anyopaque,
        else => noreturn,
    },
    in_memory: InMemory,

    pub fn toMemory(f: Image) InMemory {
        return switch (f) {
            .videotoolbox => |pix_buf| pix_buf.toMemory(),
            .vaapi => @panic("TODO: load vaapi image into memory"),
            .in_memory => |in_memory| in_memory,
        };
    }

    pub const InMemory = union(enum) {
        yuv_planar: YuvPlanar,
        yuv_packed: YuvPacked,
        nv12: Nv12,
        rgb: Rgb,

        pub const Rgb = struct {
            layout: Layout,
            pixels: [*]u8,
            stride: u32,
            color: ColorRepr.Rgb,

            pub const Layout = enum {
                /// 4 byte array format {B,G,R,A}; also equivalent to 32-bit little-endian A:R:G:B
                bgra8888,
                /// 4 byte array format {B,G,R,x}; also equivalent to 32-bit little-endian x:R:G:B
                bgrx8888,
                /// 4 byte array format {R,G,B,A}; also equivalent to 32-bit little-endian A:B:G:R
                rgba8888,
                /// 4 byte array format {R,G,B,x}; also equivalent to 32-bit little-endian x:B:G:R
                rgbx8888,
                /// 4 byte array format {A,B,G,R}; also equivalent to 32-bit little-endian R:G:B:A
                abgr8888,
                /// 4 byte array format {x,B,G,R}; also equivalent to 32-bit little-endian R:G:B:x
                xbgr8888,
                /// 4 byte array format {A,R,G,B}; also equivalent to 32-bit little-endian B:G:R:A
                argb8888,
                /// 4 byte array format {x,R,G,B}; also equivalent to 32-bit little-endian B:G:R:x
                xrgb8888,
                /// 3 byte array format {B,G,R}.
                bgr888,
                /// 3 byte array format {R,G,B}.
                rgb888,
            };
        };

        pub const YuvPlanar = struct {
            subsampling: Subsampling,
            y: [*]u8,
            cb: [*]u8,
            cr: [*]u8,
            y_stride: u32,
            cb_stride: u32,
            cr_stride: u32,
            color: ColorRepr.Yuv,

            pub const Subsampling = enum { @"420", @"422", @"444", @"440", @"411" };
        };

        pub const YuvPacked = struct {
            layout: enum { yuyv422 },
            data: [*]u8,
            stride: u32,
            color: ColorRepr.Yuv,
        };

        pub const Nv12 = struct {
            y: [*]u8,
            cbcr: [*]u8,
            y_stride: u32,
            cbcr_stride: u32,
            color: ColorRepr.Yuv,
        };

        pub fn color(image: InMemory) ColorRepr {
            return switch (image) {
                .yuv_planar => |yuv| .{ .yuv = yuv.color },
                .yuv_packed => |yuv| .{ .yuv = yuv.color },
                .nv12 => |nv12| .{ .yuv = nv12.color },
                .rgb => |rgb| .{ .rgb = rgb.color },
            };
        }
    };
};

pub const CoreVideoPixelBuffer = opaque {
    comptime {
        std.debug.assert(builtin.target.os.tag == .macos);
    }

    extern fn frameRelease(*CoreVideoPixelBuffer) void;
    pub const release = frameRelease;

    extern fn frameGetWidth(*CoreVideoPixelBuffer) u32;
    pub const getWidth = frameGetWidth;

    extern fn frameGetHeight(*CoreVideoPixelBuffer) u32;
    pub const getHeight = frameGetHeight;

    const RawImage = extern struct {
        image_format: enum(u8) {
            yuv420p_limited = 0,
            yuv420p_full = 1,
            nv12_limited = 2,
            nv12_full = 3,
            bgra8888 = 4,
        },
        ptr1: ?*anyopaque,
        ptr2: ?*anyopaque,
        ptr3: ?*anyopaque,
        stride1: u32,
        stride2: u32,
        stride3: u32,
    };
    extern fn frameGetImage(*CoreVideoPixelBuffer) RawImage;
    pub fn toMemory(f: *CoreVideoPixelBuffer) Image.InMemory {
        const raw = frameGetImage(f);
        // TODO: we currently assume that YUV formats are using BT.709 color and that RGB formats
        // are using sRGB color, which is completely unjustified. We *should* be querying the color
        // space from Objective-C code using `CVImageBufferGetColorSpace`, but I can't be bothered
        // to do that right now, so for the moment just pray macOS agrees with our guesses.
        return switch (raw.image_format) {
            .yuv420p_limited, .yuv420p_full => |img_fmt| .{ .yuv_planar = .{
                .subsampling = .@"420",
                .y = @ptrCast(raw.ptr1),
                .y_stride = raw.stride1,
                .cb = @ptrCast(raw.ptr2),
                .cb_stride = raw.stride2,
                .cr = @ptrCast(raw.ptr3),
                .cr_stride = raw.stride3,
                .color = if (img_fmt == .yuv420p_limited) .bt709v else .bt709f,
            } },
            .nv12_limited, .nv12_full => |img_fmt| .{ .nv12 = .{
                .y = @ptrCast(raw.ptr1),
                .y_stride = raw.stride1,
                .cbcr = @ptrCast(raw.ptr2),
                .cbcr_stride = raw.stride2,
                .color = if (img_fmt == .nv12_limited) .bt709v else .bt709f,
            } },
            .bgra8888 => .{ .rgb = .{
                .layout = .bgra8888,
                .pixels = @ptrCast(raw.ptr1),
                .stride = raw.stride1,
                .color = .srgb,
            } },
        };
    }
};

/// Defined separately from `proto.media.Format.Codec` because local decoding
/// needs to support more formats, e.g. mjpeg (see webcam capture).
pub const Codec = enum {
    h264,
    hevc,
    av1,
    mjpeg,
    pub fn fromProtoCodec(codec: proto.media.Format.Codec) Codec {
        return switch (codec) {
            .h264 => .h264,
            .hevc => .hevc,
            .av1 => .av1,
        };
    }
};

const std = @import("std");
const builtin = @import("builtin");
const proto = @import("../../proto.zig");
