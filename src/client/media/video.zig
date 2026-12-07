pub const Capture = @import("video/Capture.zig");
pub const Stream = @import("video/Stream.zig");

pub const EncodedFrame = struct {
    data: []const u8,
    /// non-empty iff this packet is a keyframe
    extradata: []const u8,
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
        yuv: Yuv,
        nv12: Nv12,
        bgra: BGRx,

        pub const BGRx = struct {
            pixels: [*]u8,
            stride: u32,
        };

        pub const YuvColor = enum(u8) { bt601v, bt601f, bt709v, bt709f, bt2020v, bt2020f };
        pub const Yuv = extern struct {
            y: [*]u8,
            y_stride: u32,
            cb: [*]u8,
            cb_stride: u32,
            cr: [*]u8,
            cr_stride: u32,
            color: YuvColor,
        };
        pub const Nv12 = extern struct {
            y: [*]u8,
            y_stride: u32,
            cbcr: [*]u8,
            cbcr_stride: u32,
            color: YuvColor,
        };
    };
};

pub const CoreVideoPixelBuffer = struct {
    comptime {
        std.debug.assert(builtin.target.os.tag == .macos);
    }

    extern fn frameRelease(*CoreVideoPixelBuffer) void;
    pub const release = frameRelease;

    const RawImage = extern struct {
        ptr1: ?*anyopaque,
        ptr2: ?*anyopaque,
        ptr3: ?*anyopaque,
        stride1: u32,
        stride2: u32,
        stride3: u32,
        pixel_format: enum(u8) {
            yuv = 0,
            nv12 = 1,
            bgra = 2,
        },
    };
    extern fn frameGetImage(*CoreVideoPixelBuffer) RawImage;
    pub fn toMemory(f: *CoreVideoPixelBuffer) Image.InMemory {
        const raw = frameGetImage(f);
        return switch (raw.pixel_format) {
            .yuv => .{ .yuv = .{
                .y = @ptrCast(raw.ptr1),
                .y_stride = raw.stride1,
                .cb = @ptrCast(raw.ptr2),
                .cb_stride = raw.stride2,
                .cr = @ptrCast(raw.ptr3),
                .cr_stride = raw.stride2,
                .color = .bt709f,
            } },
            .nv12 => .{ .nv12 = .{
                .y = @ptrCast(raw.ptr1),
                .y_stride = raw.stride1,
                .cbcr = @ptrCast(raw.ptr2),
                .cbcr_stride = raw.stride2,
                .color = .bt709f,
            } },
            .bgra => .{ .bgra = .{
                .pixels = @ptrCast(raw.ptr1),
                .stride = raw.stride1,
            } },
        };
    }
};

const std = @import("std");
const builtin = @import("builtin");
