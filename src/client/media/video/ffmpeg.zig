pub fn imageToAvFrame(src: video.Image, dst: *c.AVFrame, hw_frames_ctx: ?*c.AVBufferRef) void {
    switch (src) {
        .videotoolbox => comptime unreachable, // ffmpeg not used on macos
        .vaapi => |vaapi| {
            dst.format = c.AV_PIX_FMT_VAAPI;
            dst.data[3] = @ptrCast(vaapi);
            dst.buf[0] = c.av_buffer_create(@ptrCast(vaapi), 0, &struct {
                fn noop(_: ?*anyopaque, _: ?[*]u8) callconv(.c) void {}
            }.noop, @ptrCast(vaapi), c.AV_BUFFER_FLAG_READONLY);
            dst.hw_frames_ctx = c.av_buffer_ref(hw_frames_ctx);
        },
        .in_memory => |in_memory| switch (in_memory) {
            .yuv_planar => |yuv| {
                dst.format = switch (yuv.subsampling) {
                    .@"420" => c.AV_PIX_FMT_YUV420P,
                    .@"422" => c.AV_PIX_FMT_YUV422P,
                    .@"444" => c.AV_PIX_FMT_YUV444P,
                    .@"440" => c.AV_PIX_FMT_YUV440P,
                    .@"411" => c.AV_PIX_FMT_YUV411P,
                };
                setYuvColor(dst, yuv.color);
                dst.data = .{ yuv.y, yuv.cb, yuv.cr, null, null, null, null, null };
                dst.linesize = .{ @intCast(yuv.y_stride), @intCast(yuv.cb_stride), @intCast(yuv.cr_stride), 0, 0, 0, 0, 0 };
            },
            .yuv_packed => |yuv| {
                dst.format = switch (yuv.layout) {
                    .yuyv422 => c.AV_PIX_FMT_YUYV422,
                };
                setYuvColor(dst, yuv.color);
                dst.data = .{ yuv.data, null, null, null, null, null, null, null };
                dst.linesize = .{ @intCast(yuv.stride), 0, 0, 0, 0, 0, 0, 0 };
            },
            .nv12 => |nv12| {
                dst.format = c.AV_PIX_FMT_NV12;
                setYuvColor(dst, nv12.color);
                dst.data = .{ nv12.y, nv12.cbcr, null, null, null, null, null, null };
                dst.linesize = .{ @intCast(nv12.y_stride), @intCast(nv12.cbcr_stride), 0, 0, 0, 0, 0, 0 };
            },
            .rgb => |rgb| {
                dst.format = switch (rgb.layout) {
                    .bgra8888 => c.AV_PIX_FMT_BGRA,
                    .bgrx8888 => c.AV_PIX_FMT_BGR0,
                    .rgba8888 => c.AV_PIX_FMT_RGBA,
                    .rgbx8888 => c.AV_PIX_FMT_RGB0,
                    .abgr8888 => c.AV_PIX_FMT_ABGR,
                    .xbgr8888 => c.AV_PIX_FMT_0BGR,
                    .argb8888 => c.AV_PIX_FMT_ARGB,
                    .xrgb8888 => c.AV_PIX_FMT_0RGB,
                    .bgr888 => c.AV_PIX_FMT_BGR24,
                    .rgb888 => c.AV_PIX_FMT_RGB24,
                };
                populateColorInfo(.{ .rgb = rgb.color }, .{
                    .range = &dst.color_range,
                    .space = &dst.colorspace,
                    .primaries = &dst.color_primaries,
                    .trc = &dst.color_trc,
                });
                dst.data = .{ rgb.pixels, null, null, null, null, null, null, null };
                dst.linesize = .{ @intCast(rgb.stride), 0, 0, 0, 0, 0, 0, 0 };
            },
        },
    }
}
fn setYuvColor(dst: *c.AVFrame, yuv_color: video.ColorRepr.Yuv) void {
    populateColorInfo(.{ .yuv = yuv_color }, .{
        .range = &dst.color_range,
        .space = &dst.colorspace,
        .primaries = &dst.color_primaries,
        .trc = &dst.color_trc,
    });
}

pub fn populateColorInfo(color: video.ColorRepr, dst: struct {
    range: *c.AVColorRange,
    space: *c.AVColorSpace,
    primaries: *c.AVColorPrimaries,
    trc: *c.AVColorTransferCharacteristic,
}) void {
    dst.primaries.*, dst.trc.*, dst.space.*, dst.range.* = switch (color) {
        .rgb => |rgb_color| switch (rgb_color) {
            .srgb => .{ c.AVCOL_PRI_BT709, c.AVCOL_TRC_IEC61966_2_1, c.AVCOL_SPC_RGB, c.AVCOL_RANGE_JPEG },
        },
        .yuv => |yuv_color| switch (yuv_color) {
            // zig fmt: off
            .bt601v  => .{ c.AVCOL_PRI_SMPTE170M, c.AVCOL_TRC_SMPTE170M, c.AVCOL_SPC_SMPTE170M,  c.AVCOL_RANGE_MPEG },
            .bt601f  => .{ c.AVCOL_PRI_SMPTE170M, c.AVCOL_TRC_SMPTE170M, c.AVCOL_SPC_SMPTE170M,  c.AVCOL_RANGE_JPEG },
            .bt709v  => .{ c.AVCOL_PRI_BT709,     c.AVCOL_TRC_BT709,     c.AVCOL_SPC_BT709,      c.AVCOL_RANGE_MPEG },
            .bt709f  => .{ c.AVCOL_PRI_BT709,     c.AVCOL_TRC_BT709,     c.AVCOL_SPC_BT709,      c.AVCOL_RANGE_JPEG },
            .bt2020v => .{ c.AVCOL_PRI_BT2020,    c.AVCOL_TRC_BT2020_10, c.AVCOL_SPC_BT2020_NCL, c.AVCOL_RANGE_MPEG },
            .bt2020f => .{ c.AVCOL_PRI_BT2020,    c.AVCOL_TRC_BT2020_10, c.AVCOL_SPC_BT2020_NCL, c.AVCOL_RANGE_JPEG },
            // zig fmt: on
        },
    };
}

pub fn imageFromAvFrame(src: *const c.AVFrame) video.Image {
    return switch (src.format) {
        else => |pix_fmt| std.debug.panic(
            "unhandled ffmpeg pixel format: '{s}'",
            .{c.av_get_pix_fmt_name(pix_fmt)},
        ),

        c.AV_PIX_FMT_VAAPI => @panic("TODO: convert AV_PIX_FMT_VAAPI to video.Image"),

        c.AV_PIX_FMT_YUV420P => yuvPlanarFromAvFrame(src, .@"420", false),
        c.AV_PIX_FMT_YUVJ420P => yuvPlanarFromAvFrame(src, .@"420", true),
        c.AV_PIX_FMT_YUV422P => yuvPlanarFromAvFrame(src, .@"422", false),
        c.AV_PIX_FMT_YUVJ422P => yuvPlanarFromAvFrame(src, .@"422", true),
        c.AV_PIX_FMT_YUV444P => yuvPlanarFromAvFrame(src, .@"444", false),
        c.AV_PIX_FMT_YUVJ444P => yuvPlanarFromAvFrame(src, .@"444", true),
        c.AV_PIX_FMT_YUV440P => yuvPlanarFromAvFrame(src, .@"440", false),
        c.AV_PIX_FMT_YUVJ440P => yuvPlanarFromAvFrame(src, .@"440", true),
        c.AV_PIX_FMT_YUV411P => yuvPlanarFromAvFrame(src, .@"411", false),
        c.AV_PIX_FMT_YUVJ411P => yuvPlanarFromAvFrame(src, .@"411", true),

        c.AV_PIX_FMT_YUYV422 => .{ .in_memory = .{ .yuv_packed = .{
            .layout = .yuyv422,
            .data = @ptrCast(src.data[0]),
            .stride = @intCast(src.linesize[0]),
            .color = getYuvColor(src, false),
        } } },

        c.AV_PIX_FMT_NV12 => .{ .in_memory = .{ .nv12 = .{
            .y = @ptrCast(src.data[0]),
            .cbcr = @ptrCast(src.data[1]),
            .y_stride = @intCast(src.linesize[0]),
            .cbcr_stride = @intCast(src.linesize[1]),
            .color = getYuvColor(src, false),
        } } },

        c.AV_PIX_FMT_BGRA => rgbFromAvFrame(src, .bgra8888),
        c.AV_PIX_FMT_BGR0 => rgbFromAvFrame(src, .bgrx8888),
        c.AV_PIX_FMT_RGBA => rgbFromAvFrame(src, .rgba8888),
        c.AV_PIX_FMT_RGB0 => rgbFromAvFrame(src, .rgbx8888),
        c.AV_PIX_FMT_ABGR => rgbFromAvFrame(src, .abgr8888),
        c.AV_PIX_FMT_0BGR => rgbFromAvFrame(src, .xbgr8888),
        c.AV_PIX_FMT_ARGB => rgbFromAvFrame(src, .argb8888),
        c.AV_PIX_FMT_0RGB => rgbFromAvFrame(src, .xrgb8888),

        c.AV_PIX_FMT_BGR24 => rgbFromAvFrame(src, .bgr888),
        c.AV_PIX_FMT_RGB24 => rgbFromAvFrame(src, .rgb888),
    };
}
fn yuvPlanarFromAvFrame(
    src: *const c.AVFrame,
    subsampling: video.Image.InMemory.YuvPlanar.Subsampling,
    force_full_color_range: bool,
) video.Image {
    return .{ .in_memory = .{ .yuv_planar = .{
        .subsampling = subsampling,
        .y = @ptrCast(src.data[0]),
        .cb = @ptrCast(src.data[1]),
        .cr = @ptrCast(src.data[2]),
        .y_stride = @intCast(src.linesize[0]),
        .cb_stride = @intCast(src.linesize[1]),
        .cr_stride = @intCast(src.linesize[2]),
        .color = getYuvColor(src, force_full_color_range),
    } } };
}
fn getYuvColor(src: *const c.AVFrame, force_full_color_range: bool) video.ColorRepr.Yuv {
    const full: bool = force_full_color_range or switch (src.color_range) {
        else => |color_range| std.debug.panic(
            "unhandled ffmpeg color range value '{d}'",
            .{color_range},
        ),
        c.AVCOL_RANGE_UNSPECIFIED => full: {
            log.warn("unspecified color range in YUV image, assuming limited-range; check for unassigned `color_range` fields", .{});
            break :full false;
        },
        c.AVCOL_RANGE_MPEG => false,
        c.AVCOL_RANGE_JPEG => true,
    };
    return colorspace: switch (src.colorspace) {
        else => |color_space| std.debug.panic(
            "unhandled ffmpeg color space value '{d}'",
            .{color_space},
        ),
        c.AVCOL_SPC_UNSPECIFIED => {
            log.warn("unspecified color space in YUV image, assuming BT.601; check for unassigned `colorspace` fields", .{});
            continue :colorspace c.AVCOL_SPC_SMPTE170M;
        },
        // The `AVCOL_SPC_BT470BG` color space is based on a slight variant of BT.601; as a color
        // space it is functionally identical to `AVCOL_SPC_SMPTE170M`.
        c.AVCOL_SPC_BT470BG => continue :colorspace c.AVCOL_SPC_SMPTE170M,

        c.AVCOL_SPC_SMPTE170M => if (full) .bt601f else .bt601v,
        c.AVCOL_SPC_BT709 => if (full) .bt709f else .bt709v,
        c.AVCOL_SPC_BT2020_NCL => if (full) .bt2020f else .bt2020v,
    };
}
fn rgbFromAvFrame(
    src: *const c.AVFrame,
    layout: video.Image.InMemory.Rgb.Layout,
) video.Image {
    return .{
        .in_memory = .{
            .rgb = .{
                .layout = layout,
                .pixels = @ptrCast(src.data[0]),
                .stride = @intCast(src.linesize[0]),
                .color = color: {
                    if (src.colorspace == c.AVCOL_SPC_RGB and
                        src.color_primaries == c.AVCOL_PRI_BT709 and
                        src.color_trc == c.AVCOL_TRC_IEC61966_2_1)
                    {
                        break :color .srgb;
                    }

                    log.warn(
                        "unhandled ffmpmeg color primaries / transfer ('{d}','{d}'), asssuming sRGB",
                        .{ src.color_primaries, src.color_trc },
                    );
                    break :color .srgb;
                },
            },
        },
    };
}

// ffmpeg has a crappy untranslatable macro for this.
pub inline fn err2str(errnum: c_int) [c.AV_ERROR_MAX_STRING_SIZE:0]u8 {
    var buf: [c.AV_ERROR_MAX_STRING_SIZE:0]u8 = @splat(0);
    _ = c.av_make_error_string(&buf, buf.len, errnum);
    return buf;
}

const std = @import("std");
const log = std.log.scoped(.ffmpeg);

const c = @import("c");

const video = @import("../video.zig");
