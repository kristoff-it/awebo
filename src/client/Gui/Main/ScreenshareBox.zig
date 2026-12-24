const ScreenshareBox = @This();

const builtin = @import("builtin");
const std = @import("std");
const dvui = @import("dvui");
const Backend = @import("SDLBackend");
const Core = @import("../../Core.zig");
const video = @import("../../media/video.zig");

cached_texture: ?struct {
    width: u16,
    height: u16,
    pixel_format: dvui.enums.TexturePixelFormat,
    color_space: dvui.enums.TextureColorSpace,
    texture: dvui.Texture,
},
visible: bool,

pub const init: ScreenshareBox = .{ .cached_texture = null, .visible = true };

pub fn draw(sb: *ScreenshareBox, core: *Core, source: enum { camera, screen }) !void {
    const extra = @backingInt(source);

    const id = dvui.Id.extendId(null, @src(), extra);
    const millis_per_frame = std.time.ms_per_s / 60;

    if (dvui.timerDoneOrNone(id)) {
        const vc: *video.Capture = switch (source) {
            .screen => &core.screen_capture.vc,
            .camera => &core.webcam_capture.vc,
        };
        if (vc.acquireFrontFrame()) |image| {
            defer vc.releaseFrontFrame(core.io);
            const mem_image = image.toMemory();

            const pixel_format: dvui.enums.TexturePixelFormat = switch (mem_image) {
                .yuv_planar => |yuv| switch (yuv.subsampling) {
                    .@"420" => .yuv420p,
                    .@"422" => .yuv422p,
                    .@"444" => .yuv444p,
                    .@"440" => @panic("missing support for yuv440p dvui textures"),
                    .@"411" => @panic("missing support for yuv411p dvui textures"),
                },
                .yuv_packed => |yuv| switch (yuv.layout) {
                    .yuyv422 => .yuyv422,
                },
                .nv12 => .nv12,
                .rgb => |rgb| switch (rgb.layout) {
                    .bgra8888 => .bgra_32,
                    .bgrx8888 => .bgrx_32,
                    .rgba8888 => .rgba_32,
                    .rgbx8888 => .rgbx_32,
                    .abgr8888 => .abgr_32,
                    .xbgr8888 => .xbgr_32,
                    .argb8888 => .argb_32,
                    .xrgb8888 => .xrgb_32,
                    .bgr888 => .bgr_24,
                    .rgb888 => .rgb_24,
                },
            };
            const color_space: dvui.enums.TextureColorSpace = switch (mem_image.color()) {
                .yuv => |yuv_color| switch (yuv_color) {
                    .bt601v => .bt601_limited,
                    .bt601f => .bt601_full,
                    .bt709v => .bt709_limited,
                    .bt709f => .bt709_full,
                    .bt2020v => @panic("missing support for BT.2020 dvui textures"),
                    .bt2020f => @panic("missing support for BT.2020 dvui textures"),
                },
                .rgb => |rgb_color| switch (rgb_color) {
                    .srgb => .srgb,
                },
            };
            if (sb.cached_texture) |*cached| {
                if (cached.width != vc.active.?.config.width or
                    cached.height != vc.active.?.config.height or
                    cached.pixel_format != pixel_format or
                    cached.color_space != color_space)
                {
                    cached.texture.destroyLater();
                    sb.cached_texture = null;
                }
            }
            if (sb.cached_texture == null) {
                const tex: dvui.Texture = try .create(null, .{
                    .width = vc.active.?.config.width,
                    .height = vc.active.?.config.height,
                    .interpolation = .linear,
                    .format = pixel_format,
                    .color_space = color_space,
                });
                sb.cached_texture = .{
                    .width = vc.active.?.config.width,
                    .height = vc.active.?.config.height,
                    .pixel_format = pixel_format,
                    .color_space = color_space,
                    .texture = tex,
                };
            }
            const tex = &sb.cached_texture.?.texture;
            switch (mem_image) {
                .yuv_planar => |yuv| {
                    try tex.updatePlanar(&.{
                        .{ .pixels = yuv.y, .stride = yuv.y_stride },
                        .{ .pixels = yuv.cb, .stride = yuv.cb_stride },
                        .{ .pixels = yuv.cr, .stride = yuv.cr_stride },
                    });
                },
                .yuv_packed => |yuv| {
                    try tex.updatePlanar(&.{
                        .{ .pixels = yuv.data, .stride = yuv.stride },
                    });
                },
                .nv12 => |nv12| {
                    try tex.updatePlanar(&.{
                        .{ .pixels = nv12.y, .stride = nv12.y_stride },
                        .{ .pixels = nv12.cbcr, .stride = nv12.cbcr_stride },
                    });
                },
                .rgb => |rgb| {
                    try tex.updatePlanar(&.{
                        .{ .pixels = rgb.pixels, .stride = rgb.stride },
                    });
                },
            }
        }
        const millis = @divFloor(dvui.frameTimeNS(), 1_000_000);
        const left = @as(i32, @intCast(@rem(millis, millis_per_frame)));
        const wait = 1000 * (millis_per_frame - left);
        dvui.timer(id, wait);
    }

    const tex = (sb.cached_texture orelse return).texture;

    const preview_width_pixels: u32 = 160 * 3;
    const preview_height_pixels: u32 = preview_width_pixels *| tex.height / tex.width;

    if (!sb.visible) return;

    const extraf: f32 = @floatFromInt(extra);
    const w = dvui.floatingWindow(@src(), .{ .resize = .preserve_aspect_ratio }, .{
        .id_extra = extra,
        .gravity_x = 1.0 - 0.5 * extraf,
        .gravity_y = 1.0 - 0.5 * extraf,
        // .background = false,
        .border = null,
        .padding = .all(0),
        .margin = .all(0),
        .expand = .ratio,
        .min_size_content = .{
            .w = @floatFromInt(preview_width_pixels),
            .h = @floatFromInt(preview_height_pixels),
        },
    });
    defer w.deinit();

    try dvui.renderTexture(tex, w.wd.contentRectScale(), .{});

    if (dvui.button(@src(), "Close", .{}, .{
        .id_extra = extra,
        .gravity_x = 1,
        .gravity_y = 0,
    })) {
        sb.visible = false;
    }

    dvui.label(@src(), "{t} preview", .{source}, .{
        .id_extra = extra,
        .gravity_x = 1,
        .gravity_y = 1,
    });
}
